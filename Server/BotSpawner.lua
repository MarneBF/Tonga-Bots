-- Gives a bot a kit, a random look and a random loadout, and spawns it (SelectUnlockAssets, CreateSoldier +
-- SpawnSoldierAt). Weapons go through soldier:ApplyCustomization right after the spawn, or the gun has no model.

local Config = require('../Shared/Config')
local Log = require('Log')
local Stats = require('Stats')
local GameMode = require('Objectives/GameMode')
local Points = require('Objectives/Points')
local Sectors = require('Objectives/Sectors')
local SquadLead = require('Objectives/SquadLead')
local Mcoms = require('Objectives/Mcoms')
local Airborne = require('Objectives/Airborne')
local Vehicles = require('Vehicles')
local Clock = require('Clock')
local Perf = require('Perf')
local Perception = require('Combat/Perception')
local Water = require('Movement/Water')
local Navigator = require('Movement/Navigator')
local Flying = require('Movement/Flying')
local Driving = require('Movement/Driving')

local onLand = Water.OnLand

-- Ashore: on land and 60 m+ from every one of the team's HQ points (`hqs`) - ships' decks have soldier navmesh too.
local function nearAnyHq(position, hqs)
    for _, hq in ipairs(hqs) do
        if (hq.x - position.x) ^ 2 + (hq.z - position.z) ^ 2 < 60 * 60 then
            return true
        end
    end
    return false
end

local function ashore(position, hqs)
    if nearAnyHq(position, hqs) then
        return false
    end
    return onLand(position)
end

-- A team whose HQ spawns all stand over water: its HQ is ships. Cached per level, mode and team.
local shipBorneCache = {}
local spotCache = {} -- teamId -> { at, spots = { position } }
local refusedBeacons = {} -- beacon id -> Clock.now until which it is skipped
local refusedVehicles = {} -- vehicle id -> Clock.now until which mobile/gunner deploy is skipped
local function hqAfloat(teamId, points)
    local key = (Game:GetMapName() or "") .. ":" .. tostring(Game:GetGameMode() or "") .. ":" .. teamId
    if shipBorneCache[key] == nil then
        local any, afloat = false, true
        for _, point in ipairs(points) do
            if point.hq and point.position then
                any = true
                afloat = afloat and Water.Surface(point.position) ~= nil and not onLand(point.position)
            end
        end
        if not any then
            return false
        end
        shipBorneCache[key] = afloat
        Log.Info(string.format("spawns: team %d's HQ is %s", teamId, shipBorneCache[key] and "ships (squad spawns on squadmates ashore)" or "on land"))
    end
    return shipBorneCache[key]
end

-- Frontline pressure spawning parameters.
local FRONTLINE_RADIUS = 100.0 -- m: radius around active objectives that counts as frontline presence
local FRONTLINE_SATURATION_PER_OBJ = 6 -- allies per active frontline objective before deficit reaches zero
local FRONTLINE_SATURATION_CAP = 16 -- max saturation divisor on large multi-flag maps
local FRONTLINE_CONTESTED_BONUS = 0.35 -- pressure added when an active objective is contested, armed, or recently lost
local FRONTLINE_SECTOR_BONUS = 0.35 -- pressure added in sector modes while hostile objectives remain
local FRONTLINE_SQUAD_CHANCE_MAX = 0.85 -- max squad-spawn probability under full frontline pressure
local FRONTLINE_BEACON_MAX_DIST = 180.0 -- m: max distance from an active objective for priority squad-beacon deploy
local FRONTLINE_HALFTRACK_MAX_DIST = 175.0 -- m: max distance from an active objective for team halftrack mobile spawn
local SQUAD_VEHICLE_MAX_DIST = 220.0 -- m: max distance from an active objective for squadmate tank/halftrack gunner deploy
local FRONTLINE_SPAWN_METRIC_DIST = 140.0 -- m: max distance from an active objective counted as a frontline spawn
local FRONTLINE_MATE_SPREAD = 25.0 -- m: distance band for choosing randomly among the two frontmost teammate candidates
local FRONTLINE_FLAG_WEIGHT_FLOOR = 60.0 -- m: distance floor for inverse-distance weighted random across safe flags
local FRONTLINE_FLAG_SELF_FALLBACK = 400.0 -- m: fallback distance when a flag's only frontline target is itself
local TEAMMATE_ENEMY_CLEARANCE = 20.0 -- m: min horizontal distance from living enemies for non-squad teammate spawns
local FLAG_NEAR_ENEMY_CLEARANCE = 40.0 -- m: min enemy clearance from a flag before falling back to manual nearFlag placement
local NEAR_FLAG_SNAP_TOLERANCE = 2.0 -- m: max horizontal navmesh snap drift around a flag during nearFlag placement
local MCOM_DEDUP_DIST = 4.0 -- m: merge co-located ARM/DEFUSE MCOM interactions into one objective
local MAX_MATE_TRIES = 3 -- max teammate candidates probed per besideTeammate call
local MAX_SPAWN_MATE_PROBES = 4 -- max teammate candidates probed across all calls in one spawn

local function flatDist(a, b)
    local dx = a.x - b.x
    local dz = a.z - b.z
    return math.sqrt(dx * dx + dz * dz)
end

local function compareByDistance(a, b)
    return a.distance < b.distance
end

local function frontlineDistance(position, targets, skipKey)
    local best = math.huge
    for i = 1, #targets do
        if not skipKey or targets[i].key ~= skipKey then
            local d = flatDist(position, targets[i].position)
            if d < best then
                best = d
            end
        end
    end
    return best
end

-- Active frontline objectives for `teamId`: deduplicated live MCOMs in plant modes (attackers see live MCOMs; defenders
-- see armed MCOMs only), else hostile or threatened capturable/staging non-base flags. Returns {} when calm/all-held.
local function frontlineTargets(teamId)
    local targets = {}
    local hasUrgent = false
    local hasHostile = false
    if GameMode.HasPlantObjectives() then
        local attacker, defender = Mcoms.Teams()
        if not defender or defender == 0 then
            defender = (attacker == 1 or attacker == 2) and (3 - attacker) or 0
        end
        local isAttacker = attacker == teamId
        local armedTargets = {}
        local uniqueMcoms = {}
        for _, m in ipairs(Mcoms.List()) do
            if m.enabled and not m.destroyed and m.position then
                local armed = defender ~= 0 and Mcoms.IsArmed(m, defender) or false
                local merged = nil
                for i = 1, #uniqueMcoms do
                    if flatDist(m.position, uniqueMcoms[i].position) <= MCOM_DEDUP_DIST then
                        merged = uniqueMcoms[i]
                        break
                    end
                end
                if merged then
                    merged.armed = merged.armed or armed
                else
                    table.insert(uniqueMcoms, { position = m.position, armed = armed })
                end
            end
        end
        for i = 1, #uniqueMcoms do
            local entry = uniqueMcoms[i]
            if entry.armed then
                hasUrgent = true
                table.insert(armedTargets, entry)
            end
            if isAttacker then
                hasHostile = true
                table.insert(targets, entry)
            end
        end
        if isAttacker then
            return targets, hasUrgent, hasHostile
        end
        return armedTargets, hasUrgent, false
    end
    for _, p in ipairs(Points.List()) do
        if p.position and not Points.IsBase(p) and (Points.IsCapturable(p) or Points.IsStaging(p)) then
            local secured = Points.Secured(p, teamId)
            local threatened = Points.Threatened(p, teamId)
            if not secured or threatened then
                hasHostile = hasHostile or not secured
                hasUrgent = hasUrgent or p.contested or threatened or Points.RecentlyLost(p, teamId)
                table.insert(targets, { position = p.position, key = p.key })
            end
        end
    end
    return targets, hasUrgent, hasHostile
end

-- Frontline pressure in [0, 1]: rises when active hostile/contested objectives lack nearby friendly presence,
-- or during sector-mode pushes, biasing respawns toward the active battlefield without overriding Config.SquadSpawnChance == 0.
local function frontlinePressure(teamId, targets, hasUrgent, hasHostile, sectorMode)
    if #targets == 0 or (not hasHostile and not hasUrgent) then
        return 0.0
    end
    local r2 = FRONTLINE_RADIUS * FRONTLINE_RADIUS
    local nearFront = 0
    for _, entry in ipairs(Perception.Alive()) do
        if entry.team == teamId and entry.position then
            local ep = entry.position
            for i = 1, #targets do
                local tp = targets[i].position
                local dx = ep.x - tp.x
                local dz = ep.z - tp.z
                if dx * dx + dz * dz <= r2 then
                    nearFront += 1
                    break
                end
            end
        end
    end
    local saturation = math.min(FRONTLINE_SATURATION_CAP, FRONTLINE_SATURATION_PER_OBJ * #targets)
    local deficit = math.clamp(1.0 - nearFront / saturation, 0.0, 1.0)
    local bonus = (hasUrgent and FRONTLINE_CONTESTED_BONUS or 0.0)
        + ((sectorMode and hasHostile) and FRONTLINE_SECTOR_BONUS or 0.0)
    return math.clamp(deficit + bonus, 0.0, 1.0)
end

local function hasNearbyEnemy(position, teamId, minDist)
    local r2 = minDist * minDist
    for _, entry in ipairs(Perception.Alive()) do
        if entry.team ~= teamId and entry.position then
            local dx = entry.position.x - position.x
            local dz = entry.position.z - position.z
            if dx * dx + dz * dz < r2 then
                return true
            end
        end
    end
    return false
end

local BotSpawner = {}

-- What a spawn spot's rays stop on (Steering's obstacle flags): the world, not soldiers.
local OBSTACLE_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)
-- A hit in the last few percent of a ray counts as none (segment tests 0.97, headroom probes 0.98).
local SEGMENT_REACH = 0.97
local PROBE_REACH = 0.98

-- BFV's class kits: <Allied|Axis><Class>_Base[_US|_JPN|_Dakar] and each class's second combat role (_CombatRole2,
-- e.g. assault anti-tank). Only the ones the level loaded resolve, and SelectUnlockAssets refuses the other team's.
local KIT_NAMES = {}
for _, side in ipairs({ { "Allied", "_US" }, { "Axis", "_JPN" } }) do
    for _, class in ipairs({ "Assault", "Medic", "Support", "Recon" }) do
        for _, variant in ipairs({ "", side[2], "_Dakar", "_CombatRole2", "_CombatRole2" .. side[2] }) do
            table.insert(KIT_NAMES, { side = side[1], class = class, name = "Gameplay/Kits/CombatRoles/" .. side[1] .. class .. "_Base" .. variant })
        end
    end
end

-- The side ("Allied" / "Axis") each team's kits were accepted from, learned from the first accepted kit.
local teamSides = {}

-- The spawn points / team spawners read for each team, kept a second (spawnPoints / teamSpawners below).
local pointsCache, spawnersCache = {}, {}
local basePoints, basePointCount = {}, -1 -- (noteBasePoints below)

function BotSpawner.OnLevelLoaded()
    teamSides = {}
    pointsCache, spawnersCache = {}, {}
    basePoints, basePointCount = {}, -1
    shipBorneCache = {}
    spotCache = {}
    refusedBeacons = {}
    refusedVehicles = {}
end

-- The loaded kits as { side, class, kit }.
local function loadedKits()
    local kits = {}
    for _, entry in ipairs(KIT_NAMES) do
        local container = ResourceManager:SearchForDataContainer(entry.name)
        if container then
            table.insert(kits, { side = entry.side, class = entry.class, kit = VeniceSoldierCustomizationAsset(container) })
        end
    end
    return kits
end

-- A random look as the loadout screen builds one: a character from the kit's CharacterList, then one random part per
-- mesh slot. Picks come from the bot's own seed (seed * 2654435761 + 1), so a bot keeps its look across deploys.
local function mul32(a, b)
    local high, low = a // 65536, a % 65536
    return ((high * b) % 4294967296 * 65536 + low * b) % 4294967296
end

local function randomLook(kit, seed)
    local items = kit.CharacterList and kit.CharacterList.Characters or {}
    if #items == 0 then
        return {}
    end
    seed = (mul32(seed, 2654435761) + 1) % 4294967296
    local character = items[seed % #items + 1].Character
    if not character then
        -- Some CharacterList items have no Character asset (unresolved for this team/faction, e.g. "!bots add <n> <team>"):
        -- a default look instead of indexing nil every tick and never finishing the loadout.
        return {}
    end
    local visual = { character.UnlockData }
    for _, slot in ipairs(character.Slots or {}) do
        local options = {}
        if slot.typeInfo.name == "MeshSlot" then
            for _, mesh in ipairs(MeshSlot(slot).Meshes or {}) do
                local unlocks = mesh.UnlockAssets
                if unlocks and unlocks[1] then
                    table.insert(options, unlocks[1])
                end
            end
        end
        seed = (mul32(seed, 2654435761) + 1) % 4294967296
        if #options > 0 then
            table.insert(visual, options[(seed // 256) % #options + 1])
        end
    end
    return visual
end

local MELEE_SLOT = 7 -- WeaponSlot_7 (melee weapon, skipped by default Config.LoadoutSlots)

-- A random loadout from the kit's WeaponTable: one weapon per Config.LoadoutSlots slot, skipping leftover assets
-- (Z_Obsolete, BF1_) and "No..." placeholders. Returns the CustomizeSoldierData, a "slot:name" summary and the names.
local function randomLoadout(kit, class)
    local customization = CustomizeSoldierData()
    customization.activeSlot = WeaponSlot.WeaponSlot_0
    local parts = kit.WeaponTable and kit.WeaponTable.UnlockParts or {}
    local summary = {}
    local names = {} -- kit slot -> the asset's name
    for _, slot in ipairs(Config.LoadoutSlots) do
        local part = parts[slot + 1]
        local options = {}
        for _, unlock in ipairs(part and part.SelectableUnlocks or {}) do
            if unlock:Is("SoldierWeaponUnlockAsset") then
                local weapon = SoldierWeaponUnlockAsset(unlock)
                local name = tostring(weapon.Name)
                if not name:find("Z_Obsolete", 1, true) and not name:find("/BF1_", 1, true)
                    and not (name:match("[^/]+$") or ""):find("^No") then
                    table.insert(options, weapon)
                end
            end
        end
        -- (A slot with only "No..." entries is left alone.)
        if #options > 0 then
            -- (Not the anti-air launcher when the kit offers another: bots need launchers against armour.)
            if slot == 2 then
                local notAir = {}
                for _, weapon in ipairs(options) do
                    if not tostring(weapon.Name):find("AntiAir", 1, true) then
                        table.insert(notAir, weapon)
                    end
                end
                if #notAir > 0 then
                    options = notAir
                end
            end
            local pick = options[math.random(#options)]
            -- Slot 5: one assault / support deploy in three takes the AT mine, another assault one in three the lunge
            -- mine, and two scouts in three the spawn beacon (a plain random pick gave almost no mine carriers).
            if slot == 5 then
                local roll = math.random(0, 2)
                local prefer = (class == "Assault" or class == "Support") and roll == 0 and "AntiTank_Mine"
                    or class == "Assault" and roll == 1 and "LungeMine"
                    or class == "Recon" and roll ~= 2 and "SpawnBeacon" or nil
                if prefer then
                    local preferred = {}
                    for _, weapon in ipairs(options) do
                        if tostring(weapon.Name):find(prefer, 1, true) then
                            table.insert(preferred, weapon)
                        end
                    end
                    if #preferred > 0 then
                        pick = preferred[math.random(#preferred)]
                    end
                end
            end
            local entry = UnlockWeaponAndSlot()
            entry.slot = slot
            entry.weapon = pick
            customization.weapons:add(entry)
            names[slot] = tostring(entry.weapon.Name)
            table.insert(summary, slot .. ":" .. (names[slot]:match("[^/]+$") or "?"))
        end
    end
    -- The kit's fixed items (parts with a single choice): the medic's syringe (without it the game refuses a medic
    -- revive), the squad leader radio, the MCOM arming satchel. Also pick a slot 7 melee weapon when the kit exposes
    -- selectable melee unlocks (Config.LoadoutSlots skips slot 7 by default).
    local chosen = {}
    for _, slot in ipairs(Config.LoadoutSlots) do
        chosen[slot] = true
    end
    for index, part in ipairs(parts) do
        local slot = index - 1
        local unlocks = part.SelectableUnlocks or {}
        if not chosen[slot] and #unlocks == 1 and unlocks[1]:Is("SoldierWeaponUnlockAsset") then
            local entry = UnlockWeaponAndSlot()
            entry.slot = slot
            entry.weapon = SoldierWeaponUnlockAsset(unlocks[1])
            customization.weapons:add(entry)
            names[slot] = tostring(entry.weapon.Name)
            table.insert(summary, slot .. ":" .. (names[slot]:match("[^/]+$") or "?"))
        elseif not chosen[slot] and slot == MELEE_SLOT and #unlocks > 1 then
            local meleeOptions = {}
            for _, unlock in ipairs(unlocks) do
                if unlock:Is("SoldierWeaponUnlockAsset") then
                    local weapon = SoldierWeaponUnlockAsset(unlock)
                    local rawName = weapon.Name
                    local name = type(rawName) == "string" and rawName or ""
                    local leaf = name:match("[^/]+$") or ""
                    if name ~= "" and name ~= "?" and leaf ~= "" and leaf ~= "?"
                        and not name:find("Z_Obsolete", 1, true) and not name:find("/BF1_", 1, true)
                        and not leaf:find("^No") then
                        table.insert(meleeOptions, weapon)
                    end
                end
            end
            if #meleeOptions > 0 then
                local entry = UnlockWeaponAndSlot()
                entry.slot = slot
                entry.weapon = meleeOptions[math.random(#meleeOptions)]
                customization.weapons:add(entry)
                names[slot] = tostring(entry.weapon.Name)
                table.insert(summary, slot .. ":" .. (names[slot]:match("[^/]+$") or "?"))
            end
        end
    end
    return customization, table.concat(summary, " "), names
end

-- Balanced class mix: target shares of the team's infantry, humans included.
local CLASSES = { "Assault", "Medic", "Support", "Recon" }
local CLASS_TARGETS = { Assault = 0.35, Medic = 0.25, Support = 0.25, Recon = 0.15 }
local ARMOUR_CLASS_TARGETS = { Assault = 0.50, Medic = 0.22, Support = 0.20, Recon = 0.08 }

-- The class of a player's kit by its name, or nil (tanker, pilot, no kit). selectedKit is a plain DataContainer: Name
-- reads only through the asset cast.
local function kitClassOf(kit)
    local name = kit and kit:Is("VeniceSoldierCustomizationAsset") and tostring(VeniceSoldierCustomizationAsset(kit).Name) or ""
    for _, class in ipairs(CLASSES) do
        if name:find(class, 1, true) then
            return class
        end
    end
    return nil
end

-- The classes in the order this deploy wants them: the one furthest below its share of the team first, with a little
-- noise (0..0.08) so squads aren't filled strictly in turn.
local function classesByNeed(player)
    local counts, total = {}, 0
    for _, other in ipairs(PlayerManager:GetPlayers()) do
        if other.id ~= player.id and other.teamId == player.teamId then
            local class = kitClassOf(other.selectedKit)
            if class then
                counts[class] = (counts[class] or 0) + 1
                total += 1
            end
        end
    end
    -- Enemy armour crewed: more assaults (the only class with a rocket launcher) and fewer scouts.
    local targets = CLASS_TARGETS
    for _, v in ipairs(Vehicles.List()) do
        if v.armour and v.crewTeam ~= 0 and v.crewTeam ~= player.teamId then
            targets = ARMOUR_CLASS_TARGETS
            break
        end
    end
    local order = {}
    for _, class in ipairs(CLASSES) do
        table.insert(order, { class = class, need = targets[class] - (counts[class] or 0) / (total + 1) + math.random() * 0.08 })
    end
    table.sort(order, function(a, b)
        return a.need > b.need
    end)
    return order
end

-- Selects a kit with a random look: a variant of the class the team needs most, else any class; once a team's side is
-- known, the other side's kits are skipped (they're refused). True when one was accepted.
function BotSpawner.SelectKit(bot)
    local player = bot.player
    local kits = loadedKits()
    local side = teamSides[player.teamId]
    local wanted = classesByNeed(player)[1].class
    bot.lookSeed = bot.lookSeed or math.random(0, 268435455) -- (one per bot)
    local function try(class)
        local variants = {}
        for _, entry in ipairs(kits) do
            if (not class or entry.class == class) and (not side or entry.side == side) then
                table.insert(variants, entry)
            end
        end
        while #variants > 0 do
            local entry = table.remove(variants, math.random(#variants))
            if player:SelectUnlockAssets(entry.kit, randomLook(entry.kit, bot.lookSeed), {}) then
                teamSides[player.teamId] = entry.side
                bot.kit = entry.kit
                bot.kitClass = entry.class -- "Assault" / "Medic" / "Support" / "Recon"
                return true
            end
        end
        return false
    end
    if try(wanted) or try(nil) then
        return true
    end
    Log.Limited("no kit", string.format("%s: no kit of team %d accepted (%d kits loaded)", bot.name, player.teamId, #kits))
    return false
end

-- readSpawnPoints: the game's spawn spots teamId may use, per HQ or held, in-play flag: { name, hq, spots, spawner,
-- position }; also per point why it gave none, and the flags the team doesn't hold ({ position }, to face).
-- HQ bases: the capture points already owned and captured when the point set appears (a new set = a new count). In
-- Rush every point starts owned, so no Rush point is a spawn flag. (OnLevelLoaded clears basePoints / basePointCount.)
local function noteBasePoints()
    local list = {}
    local iterator = EntityManager:GetIterator("ServerCapturePointEntity")
    local entity = iterator:Next()
    while entity do
        table.insert(list, CapturePointEntity(entity))
        entity = iterator:Next()
    end
    if #list ~= basePointCount then
        basePointCount = #list
        basePoints = {}
        for _, point in ipairs(list) do
            if (point.team or 0) ~= 0 and point.isControlled then
                basePoints[point.uniqueId] = true
            end
        end
    end
end

local function readSpawnPoints(teamId)
    noteBasePoints()
    local points, why, others = {}, {}, {}
    local iterator = EntityManager:GetIterator("ServerCapturePointEntity")
    local entity = iterator:Next()
    while entity do
        local point = CapturePointEntity(entity)
        local hq = basePoints[point.uniqueId] == true
        -- A "base" the game makes capturable is a flag (a team can start holding real flags). Not in sector modes,
        -- where it kept the next sector from opening.
        if hq and point.isCaptureEnabled and point.isEnabled and not point.isLocked and not GameMode.HasSectors() then
            basePoints[point.uniqueId] = nil
            hq = false
        end
        local spawner = point:GetSpawner(teamId)
        local spots, total = {}, 0
        if spawner then
            for _, spot in ipairs(spawner.alternateSpawns) do
                total += 1
                if spot.enabled and (spot.team == 0 or spot.team == teamId) then
                    table.insert(spots, spot.transform)
                end
            end
        end
        local heldFlag = not hq and point.team == teamId and point.isControlled and point.isEnabled
        local usable = (hq or heldFlag) and spawner and spawner.isEnabled and spawner.team == teamId
        -- The game's flag name, else its flag id (some names read empty), for the log lines.
        local name = point.name
        if type(name) ~= "string" or name == "" then
            name = "flag#" .. tostring(point.flagId)
        end
        local position = point.transform and point.transform.trans
        if usable and #spots > 0 then
            table.insert(points, { name = name, hq = hq, spots = spots, spawner = spawner, position = position,
                point = point, uniqueId = point.uniqueId })
        elseif not hq and not heldFlag and position then
            table.insert(others, { position = position })
        end
        table.insert(why, string.format("%s (%s, owner %s): spawner %s%s, %d of %d spots usable", name,
            hq and "HQ" or "flag", tostring(point.team), spawner and "yes" or "none",
            spawner and string.format(" team %s enabled %s", tostring(spawner.team), tostring(spawner.isEnabled)) or "",
            #spots, total))
        entity = iterator:Next()
    end
    return points, why, others
end

-- readSpawnPoints, cached per team for POINTS_CACHE_S (reading it on every spawn caused tick spikes). A flag that
-- changed hands meanwhile is refused by the engine and the next point is tried.
local POINTS_CACHE_S = 1.0 -- (pointsCache: teamId -> { at, points, why, others })
local function spawnPoints(teamId)
    local cache = pointsCache[teamId]
    if not cache or Clock.now - cache.at > POINTS_CACHE_S or Clock.now < cache.at then
        local start = Perf.Start()
        local points, why, others = readSpawnPoints(teamId)
        Perf.Stop("spawnPoints", start)
        cache = { at = Clock.now, points = points, why = why, others = others }
        pointsCache[teamId] = cache
    end
    return cache.points, cache.why, cache.others
end

-- The team's enabled soldier spawners that aren't a capture point's: what modes without spawn flags (TDM, Domination)
-- deploy on. Same shape as spawnPoints' list.
local function readTeamSpawners(teamId)
    local list = {}
    local iterator = EntityManager:GetIterator("ServerCharacterSpawnEntity")
    local entity = iterator:Next()
    while entity do
        local spawner = SpawnEntity(entity)
        if spawner and spawner.isEnabled and spawner.team == teamId then
            table.insert(list, { name = "team spawner " .. tostring(spawner.uniqueId), hq = true, spawner = spawner })
        end
        entity = iterator:Next()
    end
    if #list == 0 then
        Log.Limited("no team spawners " .. teamId, string.format("team %d: no enabled soldier spawner of its own either", teamId))
    end
    return list
end

-- readTeamSpawners, kept per team for POINTS_CACHE_S like spawnPoints.
local function teamSpawners(teamId)
    local cache = spawnersCache[teamId]
    if not cache or Clock.now - cache.at > POINTS_CACHE_S or Clock.now < cache.at then
        local start = Perf.Start()
        cache = { at = Clock.now, list = readTeamSpawners(teamId) }
        Perf.Stop("spawnPoints", start)
        spawnersCache[teamId] = cache
    end
    return cache.list
end

-- Whether `position` is within `radius` m of one of `teamId`'s usable spawn spots (read at most every 5 s per team).
-- For beacons: the game seems not to take a beacon near a spawn.
function BotSpawner.NearOwnSpawn(teamId, position, radius)
    local cache = spotCache[teamId]
    if not cache or Clock.now - cache.at > 5 or Clock.now < cache.at then
        cache = { at = Clock.now, spots = {} }
        for _, point in ipairs((spawnPoints(teamId))) do
            for _, transform in ipairs(point.spots) do
                table.insert(cache.spots, transform.trans)
            end
        end
        spotCache[teamId] = cache
    end
    local r2 = radius * radius
    for _, p in ipairs(cache.spots) do
        if (p.x - position.x) ^ 2 + (p.z - position.z) ^ 2 < r2 then
            return true
        end
    end
    return false
end

-- Near a held flag, when the flag's own spawn refuses: 24 tries 4-14 m around it (golden-angle spread) on navmesh, clear
-- of soldiers, inside the team's combat area, with ground and headroom, facing the nearest flag the team doesn't hold.
-- nil when no try passes.
local function nearFlag(flag, others, teamId)
    local at = flag.position
    if not at then
        return nil
    end
    local facing, facingDistance = nil, math.huge
    for _, other in ipairs(others) do
        local d = math.sqrt((other.position.x - at.x) ^ 2 + (other.position.z - at.z) ^ 2)
        if d < facingDistance then
            facing, facingDistance = other, d
        end
    end
    local occupied = {}
    for _, entry in ipairs(PlayerManager:GetSoldierSnapshot()) do
        table.insert(occupied, entry.position)
    end
    local startAngle = math.random() * 6.283
    local radiusSeed = math.random(0, 10)
    for attempt = 0, 23 do
        local angle = startAngle + 2.39996 * attempt
        local radius = 4.0 + 10.0 * ((attempt * 7 + radiusSeed) % 11) / 10.0
        local sampleX = at.x + math.cos(angle) * radius
        local sampleZ = at.z + math.sin(angle) * radius
        local spot = NavMesh:Snap(vector.create(sampleX, at.y, sampleZ))
        if spot and math.abs(spot.y - at.y) <= 12.0
            and (spot.x - sampleX) ^ 2 + (spot.z - sampleZ) ^ 2 <= NEAR_FLAG_SNAP_TOLERANCE * NEAR_FLAG_SNAP_TOLERANCE then
            local crowded = false
            for _, p in ipairs(occupied) do
                crowded = crowded or (p.x - spot.x) ^ 2 + (p.z - spot.z) ^ 2 < 1.5 * 1.5
            end
            local outsideArea = teamId and Game:IsOutsideCombatArea(spot, teamId)
            local enemyNear = teamId and hasNearbyEnemy(spot, teamId, FLAG_NEAR_ENEMY_CLEARANCE)
            local groundHit = (not crowded and not outsideArea and not enemyNear)
                and RaycastManager:Raycast(spot + vector.create(0, 1.0, 0), spot - vector.create(0, 1.5, 0), OBSTACLE_FLAGS, SEGMENT_REACH)
                or nil
            local spawnY = groundHit and (math.max(spot.y, groundHit.position.y) + 0.3) or nil
            local candidatePos = spawnY and vector.create(spot.x, spawnY, spot.z) or nil
            if candidatePos and math.abs(groundHit.position.y - spot.y) <= 0.8 and not Water.IsDeep(spot)
                and (not teamId or not Game:IsOutsideCombatArea(candidatePos, teamId))
                and RaycastManager:RaycastHits(OBSTACLE_FLAGS, candidatePos, vector.create(spot.x, spawnY + 1.8, spot.z), SEGMENT_REACH) == false then
                local fx = facing and facing.position.x - spot.x or -math.cos(angle)
                local fz = facing and facing.position.z - spot.z or -math.sin(angle)
                local fl = math.max(math.sqrt(fx * fx + fz * fz), 1e-3)
                fx, fz = fx / fl, fz / fl
                local transform = { right = vector.create(fz, 0, -fx), up = vector.create(0, 1, 0),
                    forward = vector.create(fx, 0, fz), trans = candidatePos }
                Log.Limited("flag spawn", string.format("flag spawn at the flag %s [%.1f, %.1f] %.1f m out, facing a flag %.0f m away",
                    flag.name, at.x, at.z, radius, facingDistance))
                return transform
            end
        end
    end
    return nil
end

-- The team's own spawn points through the engine: each in turn from a rotating start, the first that spawns.
-- points = all, or one flag's. 0 = spawned, else the last result.
local spawnRotation = 0
local function nativeSpawn(player, points)
    local result = 4
    if #points == 0 then
        return result
    end
    if #points > 1 then
        spawnRotation += 1 -- (only rotated with more than one candidate; -2 = not accepted, the next is tried)
    end
    for i = 0, #points - 1 do
        local point = points[(spawnRotation + i) % #points + 1]
        if point.spawner and point.spawner.isValid then
            local start = Perf.Start()
            result = player:SpawnOnSpawnPoint(point.spawner) -- (TEST PERF spawnNative: the engine's own deploy)
            Perf.Stop("spawnNative", start)
            Log.Limited("native spawn", string.format("%s: native spawn at %s %s -> %d", player.name,
                point.hq and "HQ" or "flag", point.name, result))
            if result ~= 3 and result ~= 4 and result ~= -2 then
                break
            end
        end
    end
    return result
end

-- Cheap pre-raycast gate for candidate spawn spots (combat area, HQ distance, enemy clearance, frontline range).
local function spotPrecheckAllowed(position, teamId, ashoreOnly, enemyClearance, targets, maxFrontDist)
    if Game:IsOutsideCombatArea(position, teamId) then
        return false
    end
    if ashoreOnly and nearAnyHq(position, ashoreOnly) then
        return false
    end
    if enemyClearance and hasNearbyEnemy(position, teamId, enemyClearance) then
        return false
    end
    if maxFrontDist and targets and #targets > 0 and frontlineDistance(position, targets) > maxFrontDist then
        return false
    end
    return true
end

-- Final post-raycast check once groundY / navmesh Y is resolved (re-checks 3D combat area and ashore navmesh).
local function spotFinalAllowed(position, teamId, ashoreOnly)
    if Game:IsOutsideCombatArea(position, teamId) then
        return false
    end
    if ashoreOnly and not ashore(position, ashoreOnly) then
        return false
    end
    return true
end

-- Verifies a cached spawn flag still belongs to `teamId`, is controlled and enabled, and has an enabled team spawner.
local function isFlagStillEligible(flag, teamId)
    local ent = flag.point
    if ent then
        if ent.isValid == false or ent.team ~= teamId or not ent.isControlled or not ent.isEnabled then
            return false
        end
    end
    local sp = flag.spawner
    if sp then
        if sp.isValid == false or not sp.isEnabled or sp.team ~= teamId then
            return false
        end
    end
    if flag.uniqueId ~= nil then
        local live = Points.Get(flag.uniqueId)
        if live and (not live.enabled or not Points.Secured(live, teamId)) then
            return false
        end
    end
    return true
end

-- Manual nearFlag placement is skipped if the flag is contested, threatened, or has any enemy within 40 m so a
-- refused native spawn does not drop a bot 4-14 m from an attacker capturing the flag.
local function isFlagSafeForNearSpawn(flag, teamId)
    if not isFlagStillEligible(flag, teamId) then
        return false
    end
    if flag.point and flag.point.isContested then
        return false
    end
    if flag.uniqueId ~= nil then
        local live = Points.Get(flag.uniqueId)
        if live and (live.contested or Points.Threatened(live, teamId)) then
            return false
        end
    end
    if flag.position and hasNearbyEnemy(flag.position, teamId, FLAG_NEAR_ENEMY_CLEARANCE) then
        return false
    end
    return true
end

-- Beside a teammate: a squadmate (squadOnly), or anyone on the team. nil when there is none or no spot.
-- When `targets` is non-empty, prefers candidates closest to the active frontline and probes up to MAX_MATE_TRIES
-- candidates (bounded by shared `triedMates` and `probeBudget`). Final offset spots are re-checked for combat area,
-- ashore requirement, enemy clearance, and max frontline distance.
local function besideTeammate(player, squadOnly, atArmed, ashoreOnly, targets, maxFrontDist, enemyClearance, triedMates, probeBudget)
    if squadOnly and player.squadId == 0 then
        return nil -- no squad
    end
    if probeBudget and probeBudget.left <= 0 then
        return nil
    end
    local nearObjective = GameMode.HasPlantObjectives()
    local mates = {}
    local candidates = squadOnly and PlayerManager:GetPlayersBySquad(player.teamId, player.squadId)
        or PlayerManager:GetPlayersByTeam(player.teamId)
    for _, mate in ipairs(candidates) do
        -- Living teammate on foot inside the combat area, not in combat (game's own 5 s rule; never block
        -- enemy-flag / proximity spawns, which starved Breakthrough/Frontlines attackers).
        if mate ~= player and not (triedMates and triedMates[mate.id])
            and mate.soldier and mate.soldier.isAlive and not mate.inVehicle then
            local at = mate.soldier.worldTransform and mate.soldier.worldTransform.trans
            if not at or Game:IsOutsideCombatArea(at, player.teamId) then
                -- Skip teammates outside the combat area (prevents instant deserter spawns).
            elseif Perception.InCombat(mate.id) then
                Stats.Add("squadSpawnSkippedInCombat")
            elseif ashoreOnly and not ashore(at, ashoreOnly) then
                -- Skip teammates still on ship decks when deploying ashore.
            elseif enemyClearance and hasNearbyEnemy(at, player.teamId, enemyClearance) then
                -- Keep non-squad frontline reinforcements clear of immediate enemy contact.
            else
                table.insert(mates, mate)
            end
        end
    end
    -- Drop teammates currently swimming/submerged or trapped in a NavMesh dead-end before picking armed/objective mates
    -- (prevents spawning squadmates into flooded pits or turning a long-stuck teammate into a corner spawn-magnet).
    for i = #mates, 1, -1 do
        local mPos = mates[i].soldier and mates[i].soldier.worldTransform and mates[i].soldier.worldTransform.trans
        if not mPos or Water.InWater(mPos.x, mPos.y, mPos.z) then
            table.remove(mates, i)
        elseif Navigator.IsTrapped and Navigator.IsTrapped(mates[i].id) then
            Stats.Add("squadSpawnSkippedTrapped")
            table.remove(mates, i)
        end
    end
    if #mates == 0 then
        return nil
    end
    local maxTries = probeBudget and math.min(MAX_MATE_TRIES, probeBudget.left) or MAX_MATE_TRIES
    -- atArmed (Rush, an own armed MCOM): the living squadmate nearest one of the team's own armed MCOMs (within 80 m of it),
    -- as a player deploys on the one at the MCOM the moment it is armed. None that close: nil (the usual spawn).
    local ordered = {}
    if atArmed then
        local best, bestDistance = nil, math.huge
        for _, mate in ipairs(mates) do
            local at = mate.soldier.worldTransform.trans
            local armed = Mcoms.NearestArmedOwn(player.teamId, at, 80)
                or (GameMode.IsAirborne() and Airborne.ThreatenedGunNear(at, 80))
                or (GameMode.IsAirborne() and atArmed == "anyGun" and Airborne.LiveGunNear(at, 80))
            local d = armed and flatDist(armed.position, at) or math.huge
            if d < bestDistance then
                best, bestDistance = mate, d
            end
        end
        if not best then
            return nil
        end
        ordered[1] = best
    elseif targets and #targets > 0 then
        local byDistance = {}
        for _, mate in ipairs(mates) do
            local d = frontlineDistance(mate.soldier.worldTransform.trans, targets)
            if not maxFrontDist or d <= maxFrontDist then
                table.insert(byDistance, { mate = mate, distance = d })
            end
        end
        if #byDistance == 0 then
            return nil
        end
        table.sort(byDistance, compareByDistance)
        if nearObjective and #byDistance > 1 and byDistance[1].distance < math.huge then
            Stats.Add("rushSquadSpawnsNearObjective")
        end
        -- Randomize between the two frontmost candidates when they are close in distance so spawns do not stack on one soldier.
        if #byDistance >= 2 and byDistance[2].distance <= byDistance[1].distance + FRONTLINE_MATE_SPREAD
            and math.random(2) == 2 then
            byDistance[1], byDistance[2] = byDistance[2], byDistance[1]
        end
        for i = 1, math.min(maxTries, #byDistance) do
            ordered[i] = byDistance[i].mate
        end
    else
        if maxFrontDist then
            return nil
        end
        for i = 1, math.min(maxTries, #mates) do
            local pick = math.random(i, #mates)
            mates[i], mates[pick] = mates[pick], mates[i]
            ordered[i] = mates[i]
        end
    end
    -- A spot in rings of 2 / 3 / 4 m round each candidate teammate: nobody within 1.2 m, a clear line from its chest
    -- (else bots land behind walls), real ground height via raycast, navmesh within 0.8 m up / 0.6 m across, 1.8 m headroom.
    local occupied = {}
    for _, entry in ipairs(PlayerManager:GetSoldierSnapshot()) do
        table.insert(occupied, entry.position)
    end
    for mIdx = 1, #ordered do
        local mate = ordered[mIdx]
        if triedMates then
            triedMates[mate.id] = true
        end
        if probeBudget then
            probeBudget.left -= 1
        end
        local transform = mate.soldier.worldTransform
        local at = transform.trans
        local chest = at + vector.create(0, 1.3, 0)
        local startAngle = math.random() * 2 * math.pi
        for ring = 0, 2 do
            local radius = 2 + ring
            for i = 0, 7 do
                local angle = startAngle + 0.785398 * i
                local x, z = at.x + math.cos(angle) * radius, at.z + math.sin(angle) * radius
                local crowded = false
                for _, p in ipairs(occupied) do
                    crowded = crowded or (p.x - x) ^ 2 + (p.z - z) ^ 2 < 1.2 * 1.2
                end
                if not crowded
                    and spotPrecheckAllowed(vector.create(x, at.y, z), player.teamId, ashoreOnly, enemyClearance, targets, maxFrontDist) then
                    local wall = RaycastManager:RaycastHits(OBSTACLE_FLAGS, chest, vector.create(x, at.y + 1.3, z), SEGMENT_REACH)
                    local groundHit = wall == false
                        and RaycastManager:Raycast(vector.create(x, at.y + 1.3, z), vector.create(x, at.y - 2.0, z), OBSTACLE_FLAGS, SEGMENT_REACH)
                        or nil
                    local groundY = groundHit and groundHit.position.y or nil
                    local spot = groundY and NavMesh:Snap(vector.create(x, groundY, z)) or nil
                    if spot and math.abs(spot.y - at.y) <= 0.8 and math.abs(spot.y - groundY) <= 0.6
                        and (spot.x - x) ^ 2 + (spot.z - z) ^ 2 <= 0.6 * 0.6 and not Water.IsDeep(spot) then
                        local spawnY = math.max(spot.y, groundY) + 0.3
                        local candidatePos = vector.create(x, spawnY, z)
                        if spotFinalAllowed(candidatePos, player.teamId, ashoreOnly)
                            and RaycastManager:RaycastHits(OBSTACLE_FLAGS, candidatePos, vector.create(x, spawnY + 1.8, z), PROBE_REACH) == false then
                            -- Always place above both the physical ground hit and navmesh (never use stale mate at.y on slopes/stairs).
                            transform.trans = candidatePos
                            return transform, mate.name
                        end
                    end
                end
            end
        end
    end
    Stats.Add("squadSpawnNoSpot")
    return nil
end

-- Where a bot spawns, in this order:
--  - squad spawn: a coin flip once the team holds a flag (always allowed in sector modes), boosted by frontline pressure;
--    never for first-sector defenders;
--  - flag spawn: weighted random over safe held flags biased toward the frontline (or the human-ordered flag first),
--    else (not Rush, and only when the flag has no enemy within 40 m and is not threatened) a placed spot near it;
--  - neither: beside a safe teammate in flag modes;
--  - else the team's own spawn points through the engine, each in turn.
-- Returns the transform (nil when the engine already spawned the soldier, spawned = true), where it is, and an optional
-- spot-validation guard table for awayFromOthers.
-- The spawn points with no crewed enemy armour within 80 m and fewer than 2 enemy soldiers within 40 m - all of them
-- when every one is under fire (or {} when allowEmpty is true so flag ranking can fall back to safe HQs).
local function notUnderFire(points, teamId, allowEmpty)
    local safe, enemies = {}, Perception.Alive()
    for _, p in ipairs(points) do
        local danger = false
        if p.position and not p.hq then
            for _, v in ipairs(Vehicles.List()) do
                danger = danger or (v.armour and v.crewTeam ~= 0 and v.crewTeam ~= teamId
                    and (v.position.x - p.position.x) ^ 2 + (v.position.z - p.position.z) ^ 2 < 80 * 80)
            end
            local near = 0
            for _, e in ipairs(enemies) do
                if e.team ~= teamId and (e.position.x - p.position.x) ^ 2 + (e.position.z - p.position.z) ^ 2 < 40 * 40 then
                    near += 1
                end
            end
            danger = danger or near >= 2
        end
        if not danger then
            table.insert(safe, p)
        end
    end
    if #safe > 0 and #safe < #points then
        Stats.Add("flagSpawnsAvoided")
        return safe
    end
    if #safe == 0 and allowEmpty then
        if #points > 0 then
            Stats.Add("flagSpawnsAvoided")
        end
        return safe
    end
    return points
end

local function drawWeightedFlag(entries, skipIndex)
    local total = 0.0
    for i = 1, #entries do
        if i ~= skipIndex then
            total += entries[i].weight
        end
    end
    if total <= 0.0 then
        return nil, nil
    end
    local roll = math.random() * total
    local acc = 0.0
    local lastIdx = nil
    for i = 1, #entries do
        if i ~= skipIndex then
            lastIdx = i
            acc += entries[i].weight
            if roll <= acc then
                return entries[i].flag, i
            end
        end
    end
    return lastIdx and entries[lastIdx].flag or nil, lastIdx
end

-- Picks a safe held flag (and a distinct backup) using inverse-distance weighted random over all safe flags so
-- front flags are favored without piling the whole team onto 1-2 flags. An explicit human squad order wins first.
-- Excludes each flag's own key from frontlineDistance so a threatened own flag is not artificially ranked at 0 m.
local function pickFrontlineFlag(safeFlags, targets, orderedFlagKey)
    if #safeFlags <= 1 then
        return safeFlags[1], nil
    end
    if #targets == 0 and not orderedFlagKey then
        local firstIdx = math.random(#safeFlags)
        local secondIdx = math.random(#safeFlags - 1)
        if secondIdx >= firstIdx then
            secondIdx += 1
        end
        return safeFlags[firstIdx], safeFlags[secondIdx]
    end
    local entries = {}
    local orderedIdx = nil
    for i = 1, #safeFlags do
        local f = safeFlags[i]
        if orderedFlagKey ~= nil and f.uniqueId == orderedFlagKey then
            orderedIdx = i
        end
        local d = (f.position and #targets > 0) and frontlineDistance(f.position, targets, f.uniqueId) or math.huge
        if d == math.huge then
            d = FRONTLINE_FLAG_SELF_FALLBACK
        end
        entries[i] = { flag = f, weight = 1.0 / (FRONTLINE_FLAG_WEIGHT_FLOOR + d) }
    end
    if orderedIdx then
        local backup = drawWeightedFlag(entries, orderedIdx)
        return entries[orderedIdx].flag, backup
    end
    local first, firstIdx = drawWeightedFlag(entries, nil)
    local second = drawWeightedFlag(entries, firstIdx)
    return first, second
end

-- Returns the distance to the closest valid non-refused squad beacon (or math.huge if none exists).
local function bestSquadBeaconDistance(player, teamId, targets, ashoreHqs)
    if player.squadId == 0 or #targets == 0 then
        return math.huge
    end
    local best = math.huge
    for _, beacon in ipairs(Vehicles.Beacons()) do
        local creator = beacon.creator
        local left = beacon.entity and beacon.entity.isValid and beacon.entity.mobileSpawnsLeft
        local pos = beacon.position
        if creator and creator.isValid and creator.teamId == teamId and creator.squadId == player.squadId
            and left and left ~= 0 and Clock.now >= (refusedBeacons[beacon.id] or 0)
            and pos and not Game:IsOutsideCombatArea(pos, teamId)
            and (not ashoreHqs or ashore(pos, ashoreHqs)) then
            local d = frontlineDistance(pos, targets)
            if d < best then
                best = d
            end
        end
    end
    return best
end

-- Tries the frontmost valid squad spawn beacon; returns (spawned, where, attempted).
-- When `priorityOnly` is true, only beacons within FRONTLINE_BEACON_MAX_DIST of an active objective (or ashore on
-- ship-borne maps) are considered so rear beacons do not override normal deploys.
local function trySquadBeacon(bot, teamId, targets, ashoreHqs, priorityOnly)
    local player = bot.player
    if player.squadId == 0 then
        return false, nil, false
    end
    local eligible = {}
    for _, beacon in ipairs(Vehicles.Beacons()) do
        local creator = beacon.creator
        local left = beacon.entity and beacon.entity.isValid and beacon.entity.mobileSpawnsLeft
        local pos = beacon.position
        if creator and creator.isValid and creator.teamId == teamId and creator.squadId == player.squadId
            and left and left ~= 0 and Clock.now >= (refusedBeacons[beacon.id] or 0)
            and (not pos or not Game:IsOutsideCombatArea(pos, teamId))
            and (not ashoreHqs or (pos and ashore(pos, ashoreHqs))) then
            local d = (pos and #targets > 0) and frontlineDistance(pos, targets) or math.huge
            if not priorityOnly or ashoreHqs ~= nil or d <= FRONTLINE_BEACON_MAX_DIST then
                table.insert(eligible, { beacon = beacon, creator = creator, left = left, distance = d })
            end
        end
    end
    if #eligible == 0 then
        return false, nil, false
    end
    table.sort(eligible, compareByDistance)
    local pick = eligible[1]
    local beacon = pick.beacon
    local pos = beacon.position
    local result = player:SpawnOnVehicle(beacon.entity)
    Log.Limited("beacon spawn", string.format("%s deploys on %s's spawn beacon at [%.0f, %.0f] (%d left) -> %d%s", bot.name,
        tostring(pick.creator.name), pos and pos.x or 0, pos and pos.z or 0, pick.left, result,
        result == 0 and "" or " (4 squad/team, 6 combat area, 9 none left / not yet)"))
    if result == 0 then
        bot.shipBorneAt = nil
        Stats.Add("spawnsOnBeacon")
        if priorityOnly then
            Stats.Add("frontlineBeaconSpawns")
        end
        return true, "beacon of " .. tostring(pick.creator.name), true
    end
    Stats.Add("beaconSpawnRefused")
    refusedBeacons[beacon.id] = Clock.now + 30
    return false, nil, true
end

local function enemyNearVehicle(pos, teamId, range)
    local rangeSq = range * range
    for _, entry in ipairs(Perception.Alive()) do
        if entry.team ~= teamId and (entry.team == 1 or entry.team == 2) and entry.feet then
            local dx = entry.feet.x - pos.x
            local dz = entry.feet.z - pos.z
            if dx * dx + dz * dz <= rangeSq then
                return true
            end
        end
    end
    return false
end

-- Deploys into a squadmate's tank/halftrack gunner seat (prioritising a human squadmate) or onto a friendly
-- frontline halftrack acting as a team mobile spawn point.
local function tryMobileSpawnVehicle(bot, teamId, targets, ashoreHqs, allowSquad, allowTeamHalftrack)
    local player = bot.player
    local eligible = {}
    for _, v in ipairs(Vehicles.List()) do
        local ent = v.entity
        local pos = v.position
        if v.groundHull and ent and ent.isValid and ent.acceptsPlayers and pos
            and Clock.now >= (refusedVehicles[v.id] or 0)
            and not Game:IsOutsideCombatArea(pos, teamId)
            and (not ashoreHqs or ashore(pos, ashoreHqs)) then
            local healthy = not (v.health and v.maxHealth and v.maxHealth > 0 and v.health / v.maxHealth < 0.28)
            local freeSeat = false
            if healthy and ent.entryCount > 1 then
                for s = 1, ent.entryCount - 1 do
                    if not ent:GetPlayerInEntry(s) then
                        freeSeat = true
                        break
                    end
                end
            end
            if freeSeat then
                local lower = (v.type or ""):lower()
                local isHalftrack = lower:find("/veh_halftrack_", 1, true) ~= nil
                local driver = ent:GetPlayerInEntry(0)
                local squadMatch = allowSquad and player.squadId ~= 0 and driver and driver.isValid and driver ~= player
                    and driver.teamId == teamId and driver.squadId == player.squadId
                    and (v.armour or isHalftrack)
                local d = (#targets > 0) and frontlineDistance(pos, targets) or math.huge
                if squadMatch then
                    local humanDriven = driver.onlineId ~= 0
                    if humanDriven or d <= SQUAD_VEHICLE_MAX_DIST then
                        local score = (d < math.huge and d or 80.0) - (humanDriven and 90.0 or 20.0)
                        local shortType = (v.type or "?"):match("[^/]+$") or "vehicle"
                        table.insert(eligible, {
                            v = v,
                            squadVehicle = true,
                            humanDriven = humanDriven,
                            distance = score,
                            label = (humanDriven and "human squadmate's " or "squadmate's ") .. shortType,
                        })
                    end
                elseif allowTeamHalftrack and isHalftrack and (v.crewTeam == teamId or (v.crewTeam == 0 and v.lastTeam == teamId)) then
                    if ashoreHqs ~= nil or d <= FRONTLINE_HALFTRACK_MAX_DIST then
                        if v.crewTeam == teamId or not enemyNearVehicle(pos, teamId, 18.0) then
                            local shortType = (v.type or "?"):match("[^/]+$") or "halftrack"
                            table.insert(eligible, {
                                v = v,
                                squadVehicle = false,
                                humanDriven = false,
                                distance = d,
                                label = "mobile-spawn " .. shortType,
                            })
                        end
                    end
                end
            end
        end
    end
    if #eligible == 0 then
        return false, nil, false
    end
    table.sort(eligible, compareByDistance)
    local pick = eligible[1]
    local chance = pick.humanDriven and 0.80 or (pick.squadVehicle and 0.45 or 0.38)
    if math.random() >= chance then
        return false, nil, false
    end
    local result = player:SpawnOnVehicle(pick.v.entity)
    Log.Limited("vehicle spawn", string.format("%s deploys into %s at [%.0f, %.0f] -> %d", bot.name, pick.label,
        pick.v.position.x, pick.v.position.z, result))
    if result == 0 then
        bot.shipBorneAt = nil
        Stats.Add(pick.squadVehicle and "spawnsInSquadVehicle" or "spawnsOnHalftrack")
        return true, pick.label, true
    end
    Stats.Add("vehicleSpawnRefused")
    refusedVehicles[pick.v.id] = Clock.now + 30
    return false, nil, true
end

local function spawnTransform(bot)
    local player = bot.player
    local teamId = player.teamId
    bot.shipBorneAt = nil -- (set below for a spawn on the HQ ships: Driving's swim ashore)
    bot._pendingSpawnBoat = nil
    -- Airborne's attackers have no ground spawn: they deploy into the transport planes (Objectives/Airborne.lua).
    if GameMode.IsAirborne() then
        local spawned, why = Airborne.SpawnAttacker(bot)
        if spawned then
            return nil, "a paratroop plane", true
        elseif spawned == false then
            Log.Limited("no plane spawn", string.format("%s: no plane spawn - %s", bot.name, tostring(why)))
            return nil
        end
    end
    local flags = {}
    local points, why, others = spawnPoints(teamId)
    for _, point in ipairs(points) do
        if not point.hq and isFlagStillEligible(point, teamId) then
            table.insert(flags, point)
        end
    end
    local sectorMode = GameMode.HasSectors()
    local firstSectorDefender = Sectors.IsFirstSectorDefender(teamId)
    local targets, hasUrgent, hasHostile = frontlineTargets(teamId)
    local pressure = frontlinePressure(teamId, targets, hasUrgent, hasHostile, sectorMode)
    local orderedFlag = not GameMode.HasPlantObjectives() and SquadLead.OrderedFlag(bot) or nil
    local personalTargets = (orderedFlag and orderedFlag.position) and { { position = orderedFlag.position, key = orderedFlag.key } } or targets
    local hasOrderTarget = orderedFlag ~= nil and orderedFlag.position ~= nil
    local triedMates = {}
    local probeBudget = { left = MAX_SPAWN_MATE_PROBES }
    -- A defender whose own MCOM (or Airborne gun) is armed deploys on the squadmate nearest it, so it can reach the
    -- fuse in time - the HQ is too far. Not first-sector defenders: theirs are the flags.
    if GameMode.HasPlantObjectives() and not firstSectorDefender then
        local ownArmed = false
        for _, m in ipairs(Mcoms.List()) do
            ownArmed = ownArmed or (m.ownerTeam == teamId and Mcoms.IsArmed(m, teamId))
        end
        -- (Airborne: a gun a bomb is coming for counts too.)
        ownArmed = ownArmed or (GameMode.IsAirborne() and teamId ~= Mcoms.Teams() and Airborne.AnyThreatened())
        -- (Airborne's defenders: beside the squadmate nearest any live gun, every spawn - not only once one is threatened.)
        local airborneDefender = GameMode.IsAirborne() and teamId ~= Mcoms.Teams()
        if ownArmed or airborneDefender then
            local transform, mate = besideTeammate(player, true, (airborneDefender and not ownArmed) and "anyGun" or true,
                nil, nil, nil, nil, triedMates, probeBudget) -- (own squad only, as a player deploys)
            if transform then
                Stats.Add("spawnsAtArmedMcom")
                Log.Limited("armed spawn", string.format("%s deploys beside %s at its armed %s", bot.name, tostring(mate), GameMode.ObjectiveName()))
                return transform, "beside teammate " .. tostring(mate) .. " at the armed " .. GameMode.ObjectiveName()
            end
        end
    end
    -- A team on its HQ ships with no flag yet: always on a squadmate who got ashore (else every life starts with a
    -- long boat ride or swim). None ashore: squad beacons follow SquadSpawnChance, else the ships (Driving's swim).
    local shipBorne = #flags == 0 and hqAfloat(teamId, points)
    local hqs = nil
    if shipBorne then
        bot.shipBorneAt = Clock.now
        -- (The HQ's own spawn spots - its spawner entity stands 80-150 m from the decks they are on.)
        hqs = {}
        for _, point in ipairs(points) do
            if point.hq then
                for _, spot in ipairs(point.spots or {}) do
                    table.insert(hqs, spot.trans)
                end
                if point.position then
                    table.insert(hqs, point.position)
                end
            end
        end
    end
    local baseChance = Config.SquadSpawnChance or 0.0
    local beaconTried = false
    if shipBorne and not firstSectorDefender and player.squadId ~= 0 then
        local transform, mate = besideTeammate(player, true, nil, hqs, personalTargets, nil, nil, triedMates, probeBudget)
        if transform then
            bot.shipBorneAt = nil
            Stats.Add("squadSpawnsAshore")
            Log.Limited("ashore spawn", string.format("%s deploys beside %s, who got ashore", bot.name, tostring(mate)))
            return transform, "beside squadmate " .. tostring(mate) .. " ashore", false,
                { ashoreOnly = hqs, orderTarget = hasOrderTarget }, personalTargets
        end
    end
    local squadTarget = math.max(baseChance, FRONTLINE_SQUAD_CHANCE_MAX)
    local effectiveSquadChance = (baseChance > 0 and pressure > 0)
        and (baseChance + (squadTarget - baseChance) * pressure)
        or baseChance
    local canSquad = not firstSectorDefender and (#flags > 0 or sectorMode) and baseChance > 0
    local squadSpawn = canSquad and math.random() < effectiveSquadChance
    -- Frontline squad beacons follow SquadSpawnChance so a squad's whole wave does not pile onto one beacon.
    if squadSpawn and (pressure > 0 or hasOrderTarget) and not beaconTried and player.squadId ~= 0 then
        local ok, where, tried = trySquadBeacon(bot, teamId, personalTargets, shipBorne and hqs or nil, true)
        beaconTried = beaconTried or tried
        if ok then
            return nil, where, true, hasOrderTarget and { orderTarget = true } or nil, personalTargets
        end
    end
    -- A squad spawn may go into the free gunner seat of a squadmate bot's plane in the air (the deploy screen offers a
    -- squad's vehicles) - the game's own spawn-on-vehicle decides.
    if squadSpawn and player.squadId ~= 0 then
        local plane = Flying.GunnerSeatPlane(player)
        if plane then
            local result = player:SpawnOnVehicle(plane)
            Log.Limited("plane seat spawn", string.format("%s deploys into a seat of its squadmate's %s -> %d", bot.name,
                tostring(plane.controllableType):match("[^/]+$") or "?", result))
            if result == 0 then
                bot.shipBorneAt = nil
                Stats.Add("spawnsInPlaneSeat")
                return nil, "a gunner seat of a squadmate's plane", true,
                    hasOrderTarget and { orderTarget = true } or nil, personalTargets
            end
            Stats.Add("planeSeatSpawnRefused")
            Flying.GunnerSeatRefused(plane)
        end
    end
    -- Deploy into a squadmate's tank/halftrack gunner seat (prioritising human drivers) or a frontline halftrack.
    if squadSpawn and not firstSectorDefender then
        local vehOk, vehWhere = tryMobileSpawnVehicle(bot, teamId, personalTargets, shipBorne and hqs or nil, true, true)
        if vehOk then
            return nil, vehWhere, true, hasOrderTarget and { orderTarget = true } or nil, personalTargets
        end
    end
    if squadSpawn and pressure == 0 and not hasOrderTarget and not beaconTried and player.squadId ~= 0 then
        local ok, where, tried = trySquadBeacon(bot, teamId, personalTargets, shipBorne and hqs or nil, false)
        beaconTried = beaconTried or tried
        if ok then
            return nil, where, true, nil, personalTargets
        end
    end
    -- Under frontline pressure or a human squad order, compare any distant (> 180 m) squad beacon against living
    -- squadmates: prefer squadmates closer than the beacon first, then try the beacon, then fall back to farther mates.
    local distantBeaconDist = (squadSpawn and not shipBorne and (pressure > 0 or hasOrderTarget)
        and not beaconTried and player.squadId ~= 0)
        and bestSquadBeaconDistance(player, teamId, personalTargets, nil)
        or math.huge
    if squadSpawn and not shipBorne and distantBeaconDist < math.huge then
        local transform, mate = besideTeammate(player, true, nil, nil, personalTargets, distantBeaconDist, nil,
            triedMates, probeBudget)
        if transform then
            bot.shipBorneAt = nil
            Stats.Add("spawnsOnSquadmate")
            return transform, "beside squadmate " .. tostring(mate), false,
                hasOrderTarget and { orderTarget = true } or nil, personalTargets
        end
        local ok, where, tried = trySquadBeacon(bot, teamId, personalTargets, nil, false)
        beaconTried = beaconTried or tried
        if ok then
            return nil, where, true, hasOrderTarget and { orderTarget = true } or nil, personalTargets
        end
    end
    if squadSpawn and not shipBorne then
        local transform, mate = besideTeammate(player, true, nil, nil, personalTargets, nil, nil, triedMates, probeBudget)
        if transform then
            bot.shipBorneAt = nil
            Stats.Add("spawnsOnSquadmate")
            return transform, "beside squadmate " .. tostring(mate), false,
                hasOrderTarget and { orderTarget = true } or nil, personalTargets
        end
    end
    if squadSpawn and (pressure > 0 or hasOrderTarget) and not beaconTried and player.squadId ~= 0 then
        local ok, where = trySquadBeacon(bot, teamId, personalTargets, shipBorne and hqs or nil, false)
        if ok then
            return nil, where, true, hasOrderTarget and { orderTarget = true } or nil, personalTargets
        end
    end
    -- Team-wide frontline halftrack mobile spawn (even without a squad spawn, matching BFV's mobile spawn icon).
    if not squadSpawn and not firstSectorDefender and (#personalTargets > 0 or shipBorne) then
        local htOk, htWhere = tryMobileSpawnVehicle(bot, teamId, personalTargets, shipBorne and hqs or nil, false, true)
        if htOk then
            return nil, htWhere, true, hasOrderTarget and { orderTarget = true } or nil, personalTargets
        end
    end
    -- Held frontline flag: also tried when a squad spawn did not succeed, using distance-weighted random across safe
    -- flags (or the human-ordered flag first). If every held flag is under fire, skip flag ranking so the fallback
    -- can use a safe HQ or safe teammate instead.
    local wantFlag = #flags > 0 and (sectorMode or pressure > 0 or hasOrderTarget or math.random(0, #flags) ~= 0)
    if wantFlag then
        local safeFlags = notUnderFire(flags, teamId, true)
        if #safeFlags > 0 then
            local orderedFlagKey = orderedFlag and orderedFlag.key or nil
            local point, backupPoint = pickFrontlineFlag(safeFlags, personalTargets, orderedFlagKey)
            local result = nativeSpawn(player, { point })
            if result ~= 0 and backupPoint and isFlagStillEligible(backupPoint, teamId) then
                local backupResult = nativeSpawn(player, { backupPoint })
                if backupResult == 0 then
                    point, result = backupPoint, 0
                end
            end
            if result == 0 then
                Stats.Add("spawnsOnFlag")
                if #personalTargets > 0 then
                    Stats.Add("frontlineFlagSpawns")
                end
                return nil, "flag " .. point.name .. " (the flag's own spawn point)", true,
                    hasOrderTarget and { orderTarget = true } or nil, personalTargets
            end
            Stats.Add("nativeFlagSpawnRefused")
            Log.Limited("native flag refused", string.format("%s: native flag spawn at %s -> result %d - placing near the flag instead",
                bot.name, point.name, result))
            if not GameMode.IsRush() then
                local transform = nil
                if isFlagSafeForNearSpawn(point, teamId) then
                    transform = nearFlag(point, others, teamId)
                end
                if not transform and backupPoint and isFlagSafeForNearSpawn(backupPoint, teamId) then
                    transform = nearFlag(backupPoint, others, teamId)
                end
                if transform then
                    Stats.Add("spawnsNearFlag")
                    return transform, "near a captured flag", false,
                        #personalTargets > 0 and { pathStat = "frontlineFlagSpawns", orderTarget = hasOrderTarget } or nil, personalTargets
                end
            end
        end
    end
    -- Safe teammate fallback in flag modes when flag spawn was skipped or unavailable (not gated on SquadSpawnChance).
    if not firstSectorDefender and #flags > 0 then
        local transform, mate = besideTeammate(player, false, nil, nil, personalTargets, nil, TEAMMATE_ENEMY_CLEARANCE,
            triedMates, probeBudget)
        if transform then
            Stats.Add("spawnsOnTeammate")
            return transform, "beside teammate " .. tostring(mate), false,
                { enemyClearance = TEAMMATE_ENEMY_CLEARANCE, orderTarget = hasOrderTarget }, personalTargets
        end
    end
    -- No capture point gives the team a spot: the level's own team spawners (modes that spawn without flags).
    local teamSpawn = false
    if #points == 0 then
        points = teamSpawners(teamId)
        teamSpawn = #points > 0
    end
    if #points > 0 then
        -- (The danger check here too, or this rotation spawns bots on the flags it kept them off.)
        local safePoints = teamSpawn and points or notUnderFire(points, teamId)
        local result = 4
        if not teamSpawn and orderedFlag and orderedFlag.key ~= nil then
            for i = 1, #safePoints do
                if safePoints[i].uniqueId == orderedFlag.key then
                    result = nativeSpawn(player, { safePoints[i] })
                    break
                end
            end
        end
        if result ~= 0 then
            result = nativeSpawn(player, safePoints)
        end
        if result == 0 then
            if shipBorne then
                local boatV, boatSeat = Driving.PickSpawnBoat(teamId)
                if boatV and boatSeat ~= nil then
                    bot._pendingSpawnBoat = { v = boatV, seat = boatSeat }
                end
            end
            Stats.Add(teamSpawn and "spawnsAtTeamSpawner" or "spawnsAtSpawnPoint")
            return nil, teamSpawn and "a team spawner (no capture point)" or "a team spawn point", true,
                hasOrderTarget and { orderTarget = true } or nil, personalTargets
        end
        Stats.Add("nativeSpawnRefused")
        Log.Limited("native refused", string.format("%s: no team spawn point took the spawn (%d point(s), last result %d)",
            bot.name, #points, result))
        return nil
    end
    Log.Limited("no spawn spots team " .. teamId, string.format("team %d: no usable spawn spot among %d capture point(s): %s", teamId,
        #why, #why > 0 and table.concat(why, "; ") or "none found"))
    return nil
end

-- Not on top of another soldier (the game reuses a few spawn spots): within 1.2 m of one, the first free spot on rings
-- of 1.5 / 3 / 4.5 m. selfId: the bot's own player id, once its soldier is in the world (a native spawn).
local function awayFromOthers(transform, selfId, teamId, guard)
    local at = transform.trans
    local others = {}
    for _, entry in ipairs(PlayerManager:GetSoldierSnapshot()) do
        if entry.id ~= selfId and math.abs(entry.position.y - at.y) < 2.0 then
            table.insert(others, entry.position)
        end
    end
    local function crowded(x, z)
        for _, p in ipairs(others) do
            if (p.x - x) ^ 2 + (p.z - z) ^ 2 < 1.2 * 1.2 then
                return true
            end
        end
        return false
    end
    if not crowded(at.x, at.z) then
        return transform
    end
    local chest = vector.create(at.x, at.y + 1.2, at.z)
    for ring = 1, 3 do
        local radius = 1.5 * ring
        for i = 0, 7 do
            local angle = 0.785398 * i + 0.3 * ring
            local x, z = at.x + math.cos(angle) * radius, at.z + math.sin(angle) * radius
            if not crowded(x, z)
                and (not teamId or spotPrecheckAllowed(vector.create(x, at.y, z), teamId,
                    guard and guard.ashoreOnly or nil, guard and guard.enemyClearance or nil,
                    guard and guard.targets or nil, guard and guard.maxFrontDist or nil)) then
                -- Require clear line of sight from chest, real physical ground within +-1.0 m, dry surface, combat bounds,
                -- any active spawn guard (enemy clearance / frontline range / ashore), and headroom.
                local wall = RaycastManager:RaycastHits(OBSTACLE_FLAGS, chest, vector.create(x, at.y + 1.2, z), SEGMENT_REACH)
                local groundHit = wall == false
                    and RaycastManager:Raycast(vector.create(x, at.y + 1.5, z), vector.create(x, at.y - 2.0, z), OBSTACLE_FLAGS, SEGMENT_REACH)
                    or nil
                local groundY = groundHit and groundHit.position.y or nil
                if groundY and math.abs(groundY - at.y) <= 1.0 and not Water.IsDeep(vector.create(x, groundY, z)) then
                    local spawnY = groundY + 0.25
                    local candidatePos = vector.create(x, spawnY, z)
                    local allowed = not teamId or spotFinalAllowed(candidatePos, teamId, guard and guard.ashoreOnly or nil)
                    if allowed and RaycastManager:RaycastHits(OBSTACLE_FLAGS, candidatePos, vector.create(x, spawnY + 1.8, z), PROBE_REACH) == false then
                        transform.trans = candidatePos
                        Stats.Add("spawnsSeparated")
                        return transform
                    end
                end
            end
        end
    end
    Stats.Add("spawnsCrowded")
    return transform
end

-- Spawns the bot with its kit and a random loadout. True when it has a living soldier afterwards.
-- Each step is timed for TEST PERF (spawnKit / spawnSpot / ...), with a line for a spawn over SLOW_SPAWN_MS.
local SLOW_SPAWN_MS = 20
local spawnSteps = {}
local function step(name, start)
    local now = os.clock()
    Perf.Stop(name, start)
    table.insert(spawnSteps, string.format("%s %.1f", name, (now - start) * 1000))
    return now
end

function BotSpawner.Spawn(bot)
    table.clear(spawnSteps)
    local began = os.clock()
    local ok = BotSpawner.SpawnSteps(bot)
    local total = (os.clock() - began) * 1000
    if total > SLOW_SPAWN_MS then
        Stats.Add("slowSpawns")
        Log.Limited("slow spawn", string.format("%s: spawn took %.1f ms (%s)%s", bot.name, total, table.concat(spawnSteps, ", "),
            ok and "" or " - failed"))
    end
    return ok
end

function BotSpawner.SpawnSteps(bot)
    local mark = os.clock()
    -- A class every deploy, so the mix follows the team as bots die.
    local kitOk = BotSpawner.SelectKit(bot)
    mark = step("spawnKit", mark)
    if not kitOk then
        return false
    end
    local transform, where, spawned, spawnGuard, frontTargets = spawnTransform(bot)
    mark = step("spawnSpot", mark)
    if spawned then
        local soldier = bot.player.soldier
        if not soldier then
            Log.Limited("spawn failed", bot.name .. ": native spawn reported 0 but the player has no soldier")
            return false
        end
        local before = soldier.worldTransform
        transform = before
        -- (Not a soldier seated by its deploy - a paratroop plane's: the seat holds it.)
        if not bot.player.inVehicle then
            local x, z = before.trans.x, before.trans.z
            transform = awayFromOthers(before, bot.player.id, bot.player.teamId, spawnGuard)
            if transform.trans.x ~= x or transform.trans.z ~= z then
                soldier:SetPosition(transform.trans)
            end
        end
        mark = step("spawnPlace", mark)
    elseif not transform then
        Log.Limited("no spawn", bot.name .. ": no spawn spot for team " .. bot.player.teamId .. " and no living human to spawn beside")
        return false
    else
        transform = awayFromOthers(transform, nil, bot.player.teamId, spawnGuard)
        local soldier = bot.player:CreateSoldier(nil, transform)
        if not soldier or not bot.player:SpawnSoldierAt(soldier, transform, CharacterPoseType.CharacterPoseType_Stand) then
            Log.Limited("spawn failed", bot.name .. ": CreateSoldier / SpawnSoldierAt failed")
            return false
        end
        mark = step("spawnCreate", mark)
    end
    local loadout, summary, names = randomLoadout(bot.kit, bot.kitClass)
    bot.player.soldier:ApplyCustomization(loadout)
    bot.loadoutNames = names
    mark = step("spawnLoadout", mark)
    bot:ResetLife()
    local pendingBoat = bot._pendingSpawnBoat
    bot._pendingSpawnBoat = nil
    if pendingBoat then
        if Driving.AttachSpawnBoat(bot, pendingBoat.v, pendingBoat.seat) then
            where = string.format("%s (seat %d)", (pendingBoat.v.type or "?"):match("[^/]+$") or "boat", pendingBoat.seat)
        end
    end
    step("spawnReset", mark)
    Stats.Add("spawns")
    -- Per team: each spawn after the first costs the team a ticket (a revive doesn't) - with the round-end line, how fast
    -- the attackers spend theirs.
    Stats.Add("spawnsTeam" .. tostring(bot.player.teamId))
    local at = transform.trans
    if spawnGuard and spawnGuard.pathStat then
        Stats.Add(spawnGuard.pathStat)
    end
    if frontTargets and #frontTargets > 0 and frontlineDistance(at, frontTargets) <= FRONTLINE_SPAWN_METRIC_DIST then
        Stats.Add("frontlineSpawns")
        Stats.Add("frontlineSpawnsTeam" .. tostring(bot.player.teamId))
        if spawnGuard and spawnGuard.orderTarget then
            Stats.Add("frontlineOrderSpawns")
        end
    end
    Stats.Add("spawnClass_team" .. bot.player.teamId .. "_" .. tostring(bot.kitClass))
    Log.Limited("spawned", string.format("%s spawned on team %d at %s [%.1f, %.1f, %.1f] as %s with [%s]", bot.name,
        bot.player.teamId, where, at.x, at.y, at.z, tostring(bot.kit.KitId), summary))
    return true
end

return BotSpawner
