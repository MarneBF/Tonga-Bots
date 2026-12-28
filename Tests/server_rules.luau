-- Synthetic assets and host APIs. The rules, loadout, infantry selection and crew deployment modules are real.
math.randomseed(20261228)
local count = 0
local function check(value, message)
    assert(value, message)
    count += 1
end
local function noop() end
local function yes() return true end
local function no() return false end
local function identity(value) return value end
local fields = {
    'EnableMeleeWeapons', 'EnableShotguns', 'EnableHandguns', 'EnableExplosives',
    'EnableLightMachineGun', 'EnableSubMachineGun', 'EnableSemiAutoRifle', 'EnableSingleActionRifle',
    'EnableGadgets', 'EnableWeaponsForAll', 'EnableBoltActionCarbines', 'EnablePistolCarbines',
    'EnableMediumMachineGuns', 'EnableAntiMaterielRifles', 'EnableAssaultRifles', 'EnableSelfLoadingRifles',
    'EnableAntiVehicleLaunchers', 'EnableAntiInfantryLaunchers', 'EnableAmmoSupplyGadgets',
    'EnableHealingSupplyGadgets', 'EnableSelfHealGadgets', 'EnableHandGrenades', 'EnableBuildTools',
    'EnableReinforcementGadget',
}
local classes = { Assault = 1, Medic = 2, Support = 3, Recon = 4, Tanker = 5, Pilot = 6 }
local settings, assets, groups, modules, players, spawners, host
local warnings, applied, calls, mode = 0, 0, 0, ''
local serial = 0
local function container(kind, values)
    values = values or {}
    values.Is = function(_, name) return name == kind end
    return values
end
local function weapon(name, category)
    serial += 1
    local result = container('SoldierWeaponUnlockAsset', {
        Name = name, instanceGuid = string.format('00000000-0000-0000-0000-%012d', serial),
    })
    assets[name] = result
    if category then
        table.insert(groups, { Dependency = category, InvertedDependency = 0,
            WeaponUnlockGuids = { result.instanceGuid }, AdditionalDependencies = {}, IncompatibleWeaponUnlockGuids = {} })
    end
    return result
end
local emptyNames = { [0] = 'NoPrimaryWeapon', [1] = 'NoSecondaryWeapon', [2] = 'NoGadget1',
    [5] = 'NoGadget2', [6] = 'NoGrenadeWeapon', [7] = 'NoMeleeWeapon' }
local function defaults()
    settings = {}
    for _, field in ipairs(fields) do settings[field] = true end
    for i = 1, 6 do settings['Kit' .. i .. 'Enabled'] = true end
end
local function boot()
    defaults()
    assets, groups, players, spawners = {}, {}, {}, {}
    warnings, applied, calls, mode = 0, 0, 0, ''
    modules = {
        Config = { LoadoutSlots = { 0, 1, 2, 5, 6 } }, Clock = { now = 100 },
        Log = { Warn = function() warnings += 1 end, Limited = noop, Notice = noop, Info = noop },
        Stats = { Add = noop }, Perf = { Stop = noop }, Behavior = { For = function() return { antitank = 0, vehicle = 0 } end },
        GameMode = { HasSectors = no }, Vehicles = { List = function() return {} end, Track = noop },
        Driving = { Walled = no, Adopt = noop }, Flying = { LostOnSpawn = no, Adopt = noop },
    }
    host = setmetatable({
        Settings = { Get = function(name) assert(name == 'SyncedBFSettings') return settings end },
        ResourceManager = { SearchForDataContainer = function(_, name)
            if name == 'GameConfigurations/CustomGamesWeaponSettings' then
                return container('CustomGamesWeaponSettingsAsset', { WeaponSettings = groups })
            end
            return assets[name]
        end },
        CustomGamesWeaponSettingsAsset = identity, CustomGamesWeaponSetting = identity, UnlockDependency = identity,
        SoldierWeaponUnlockAsset = identity, VeniceSoldierCustomizationAsset = identity,
        VehicleSpawnerEntity = identity, SpawnEntity = identity,
        CustomizeSoldierData = function()
            local weapons = {}
            weapons.add = function(self, value) table.insert(self, value) end
            return { weapons = weapons }
        end,
        UnlockWeaponAndSlot = function() return {} end,
        WeaponSlot = { WeaponSlot_0 = 0, WeaponSlot_7 = 7 },
        RayCastFlags = setmetatable({}, { __index = function() return 0 end }),
        Game = { GetGameMode = function() return mode end, IsOutsideCombatArea = no },
        PlayerManager = { GetPlayers = function() return players end },
        EntityManager = { GetIterator = function()
            local i = 0
            return { Next = function() i += 1 return spawners[i] end }
        end },
    }, { __index = getfenv() })
    host.require = function(path)
        local name = path:match('([^/]+)$')
        if not modules[name] then
            modules[name] = sources[name] and setfenv(assert(loadstring(sources[name], name)), host)() or {}
        end
        return modules[name]
    end
    for _, name in pairs(emptyNames) do weapon('Gameplay/Weapons/Common/' .. name, 25) end
    return host.require('ServerRules'), host.require('Loadout')
end
local function kit(name, slots)
    local parts = {}
    local last = 0
    for slot in pairs(slots) do last = math.max(last, slot) end
    for slot = 0, last do parts[slot + 1] = { SelectableUnlocks = slots[slot] or {} } end
    local result = container('VeniceSoldierCustomizationAsset', { Name = name, WeaponTable = { UnlockParts = parts } })
    assets[name] = result
    return result
end
local function equipped(plan, slot)
    for _, item in ipairs(plan.customization.weapons) do
        if item.slot == slot then return item.weapon end
    end
    return nil
end
local function bot(team)
    local player = { id = team, teamId = team, isValid = true, isPersistenceReady = true, onlineId = 0 }
    player.SelectUnlockAssets = function(_, selected)
        calls += 1
        if selected.Name:find('Axis', 1, true) and team == 1 then return false end
        if selected.Name:find('Allied', 1, true) and team == 2 then return false end
        player.selectedKit = selected
        return true
    end
    player.SelectVehicleSpawn = function(_, spawner) spawner.reservedBy = player return true end
    player.CancelVehicleSpawn = function(_, spawner) spawner.reservedBy = nil end
    player.SpawnInVehicle = function()
        player.soldier = { ApplyCustomization = function(_, customization) applied += 1 player.customization = customization end }
        player.vehicle = { uniqueId = 10, isValid = true, controllableType = 'Vehicle_Tank_Test' }
        player.controlledEntryId = 0
        return 0, 0
    end
    return { player = player, name = 'rules-test', spawnedOnLevel = true, ResetLife = noop }
end

-- Every reflected category independently disables its GUID members. Asset names deliberately convey no category.
for category, field in ipairs(fields) do
    local rules = boot()
    local member = weapon('misleading/opaque', category)
    local unrelated = weapon('looks/like/' .. field, nil)
    local before = rules.Get()
    check(rules.WeaponAllowed(before, member), field .. ' enabled')
    settings[field] = false
    local after = rules.Get()
    check(not rules.WeaponAllowed(after, member), field .. ' disabled')
    check(rules.WeaponAllowed(after, unrelated), 'unlisted GUID follows native behavior')
    check(rules.WeaponAllowed(before, member), 'captured deployment snapshot stays immutable')
end
print('PASS all 24 category mappings and immutable applied snapshots')

do
    local rules = boot()
    local member = weapon('dependency/test', 2)
    local group = groups[#groups]
    group.InvertedDependency = 3
    check(not rules.WeaponAllowed(rules.Get(), member), 'inverted category rejects enabled')
    settings.EnableHandguns = false
    check(rules.WeaponAllowed(rules.Get(), member), 'inverted category accepts disabled')
    group.AdditionalDependencies = { { WeaponUnlockGuids = member.instanceGuid, DependsOnAnyOfThese = { 4, 9 } } }
    rules.Reset()
    settings.EnableExplosives, settings.EnableGadgets = false, false
    check(not rules.WeaponAllowed(rules.Get(), member), 'additional dependency requires any enabled')
    settings.EnableGadgets = true
    check(rules.WeaponAllowed(rules.Get(), member), 'additional dependency accepts one enabled')
    settings.EnableShotguns = false
    check(not rules.WeaponAllowed(rules.Get(), member), 'additional dependency cannot override a disabled base')
    group.AdditionalDependencies[1].DependsOnAnyOfThese = {}
    rules.Reset()
    settings.EnableShotguns = true
    check(not rules.WeaponAllowed(rules.Get(), member), 'empty additional alternatives reject')
    group.AdditionalDependencies = {}
    table.insert(groups, { Dependency = 4, InvertedDependency = 0, WeaponUnlockGuids = { member.instanceGuid },
        AdditionalDependencies = {}, IncompatibleWeaponUnlockGuids = {} })
    rules.Reset()
    check(rules.WeaponAllowed(rules.Get(), member), 'first GUID group wins like native validator')
    groups[#groups].IncompatibleWeaponUnlockGuids = { member.instanceGuid }
    rules.Reset()
    settings.EnableExplosives = true
    check(not rules.WeaponAllowed(rules.Get(), member), 'incompatible group rejects')
    settings.EnableExplosives = false
    check(rules.WeaponAllowed(rules.Get(), member), 'disabled incompatible group accepts')
    local spelling = table.clone(member)
    spelling.instanceGuid = '{' .. member.instanceGuid:upper() .. '}'
    check(rules.WeaponAllowed(rules.Get(), spelling), 'GUID normalization')
    local never = weapon('none', 0)
    rules.Reset()
    check(not rules.WeaponAllowed(rules.Get(), never), 'None category is disabled')
end
print('PASS native dependency, inverted, additional, incompatible and GUID semantics')

do
    local rules, loadout = boot()
    local rifle, pistol, melee = weapon('gun/opaque', 15), weapon('sidearm/opaque', 3), weapon('knife/opaque', 1)
    local fixed = weapon('fixed/supply', 19)
    local k = kit('kit/test', { [0] = { rifle }, [1] = { pistol }, [3] = { fixed }, [7] = { melee } })
    local enabled = loadout.Build(k, 'Assault', false, rules.Get())
    check(equipped(enabled, 0) == rifle and equipped(enabled, 3) == fixed, 'random and fixed equipment enabled')
    settings.EnableAssaultRifles, settings.EnableAmmoSupplyGadgets, settings.EnableMeleeWeapons = false, false, false
    local plan = loadout.Build(k, 'Assault', false, rules.Get())
    check(equipped(plan, 0).Name:find('NoPrimaryWeapon'), 'disabled primary explicitly emptied')
    check(equipped(plan, 1) == pistol, 'legal sidearm retained')
    check(equipped(plan, 3).Name:find('NoGadget1'), 'disabled fixed supply explicitly emptied')
    check(equipped(plan, 7).Name:find('NoMeleeWeapon'), 'disabled melee explicitly emptied')
    local b, inventory = bot(1), { [0] = rifle, [3] = fixed, [7] = melee }
    local soldier = { ApplyCustomization = function(_, customization)
        -- V9 only replaces supplied slots. Omitted defaults would survive.
        for _, entry in ipairs(customization.weapons) do inventory[entry.slot] = entry.weapon end
        applied += 1
    end }
    loadout.Apply(b, soldier, plan)
    check(inventory[0] ~= rifle and inventory[3] ~= fixed and inventory[7] ~= melee, 'native defaults cannot leak')
    check(b.rulesMelee == false and b.loadoutNames[1] == pistol.Name, 'combat sees applied equipment')
    settings.EnableHandguns = false
    check(applied == 1 and inventory[1] == pistol, 'no living loadout mutation after changing settings')
    assets['Gameplay/Weapons/Common/NoPrimaryWeapon'] = nil
    check(loadout.Build(k, 'Assault', false, rules.Get()) == nil, 'missing safe placeholder blocks deployment')
    check(loadout.Build({}, 'Assault', false, rules.Get()) == nil, 'missing kit weapon table blocks deployment')
end
print('PASS fixed items, explicit empty slots, missing placeholders and living bot inventory')

do
    local rules, loadout = boot()
    local old = weapon('Z_Obsolete/Test', 15)
    local bf1 = weapon('weapons/BF1_Test', 15)
    local legal = weapon('legal/Test', 5)
    local banned = weapon('random/Test', 2)
    local k = kit('kit/variants', { [0] = { old, bf1, banned, legal } })
    settings.EnableShotguns = false
    for i = 1, 100 do
        check(equipped(loadout.Build(k, 'Support', false, rules.Get()), 0) == legal, 'only legal random candidates')
    end
    local knife = weapon('knife/test', 1)
    local dakar = kit('kit/dakar', { [0] = { legal }, [7] = { knife } })
    rules.Reset()
    local plan = loadout.Build(dakar, 'Medic', true, rules.Get())
    check(equipped(plan, 0).Name:find('NoPrimaryWeapon') and equipped(plan, 7) == knife, 'Firestorm keeps melee-only loadout')
    settings.EnableMeleeWeapons = false
    plan = loadout.Build(dakar, 'Medic', true, rules.Get())
    check(equipped(plan, 7).Name:find('NoMeleeWeapon'), 'Firestorm honors disabled melee')
end
print('PASS random filtering, obsolete assets and Firestorm restrictions')

do
    local rules, loadout = boot()
    local slots = {}
    for slot in pairs(emptyNames) do
        slots[slot] = { weapon('opaque/slot' .. slot, 2) }
    end
    local k = kit('all/slots', slots)
    settings.EnableShotguns = false
    local plan = loadout.Build(k, 'Assault', false, rules.Get())
    for slot, name in pairs(emptyNames) do
        check(equipped(plan, slot).Name == 'Gameplay/Weapons/Common/' .. name, 'slot-specific empty ' .. slot)
    end
    local empty = equipped(plan, 0)
    k.WeaponTable.UnlockParts[1].SelectableUnlocks = { slots[0][1], empty }
    assets[empty.Name] = nil
    check(loadout.Build(k, 'Assault', false, rules.Get()) ~= nil, 'in-kit empty works without global search')
    check(not rules.WeaponAllowed(rules.Get(), { Name = 'missing/guid' }), 'missing instance GUID cannot bypass rules')
end
print('PASS all six empty weapon assets and in-kit placeholder fallback')

do
    local rules = boot()
    for class, index in pairs(classes) do
        settings['Kit' .. index .. 'Enabled'] = false
        check(not rules.KitAllowed(rules.Get(), class), 'class disabled ' .. class)
        settings['Kit' .. index .. 'Enabled'] = true
        check(rules.KitAllowed(rules.Get(), class), 'class enabled ' .. class)
    end
    local rifle = weapon('guns/infantry', 15)
    for _, side in ipairs({ 'Allied', 'Axis' }) do
        for _, class in ipairs({ 'Assault', 'Medic', 'Support', 'Recon' }) do
            kit('Gameplay/Kits/CombatRoles/' .. side .. class .. '_Base', { [0] = { rifle } })
        end
    end
    local spawner = host.require('BotSpawner')
    rules.Reset()
    settings.Kit1Enabled, settings.Kit2Enabled, settings.Kit3Enabled = false, false, false
    for team = 1, 2 do
        local b = bot(team)
        check(spawner.SelectKit(b) and b.kitClass == 'Recon' and b.pendingLoadout ~= nil, 'legal class fallback both teams')
    end
    settings.Kit4Enabled = false
    local b, before = bot(1), calls
    check(not spawner.SelectKit(b) and calls == before and b.pendingLoadout == nil, 'all infantry disabled cannot fall back')
    -- Saving the launcher draft has no engine side effect. A same-round redeploy still uses the active rule.
    local draft = { EnableAssaultRifles = false }
    settings.Kit1Enabled = true
    check(spawner.SelectKit(b) and equipped(b.pendingLoadout, 0) == rifle, 'saved draft does not apply this round')
    check(draft.EnableAssaultRifles == false, 'draft remains saved')
    settings.EnableAssaultRifles = draft.EnableAssaultRifles
    spawner.OnLevelLoaded()
    check(spawner.SelectKit(b) and equipped(b.pendingLoadout, 0) ~= rifle, 'next round reads applied rule')
    settings.EnableAssaultRifles = true
    rules.Reset()
    check(spawner.SelectKit(b) and equipped(b.pendingLoadout, 0) == rifle, 'reenabling next round restores candidates')
end
print('PASS six classes, both teams, all-disabled case and next-round save timing')

for team = 1, 2 do
    local rules = boot()
    local gun = weapon('native/default-gun', 15)
    kit('Gameplay/Kits/CombatRoles/' .. (team == 1 and 'Allied' or 'Axis') .. 'Assault_Base', { [0] = { gun } })
    local b = bot(team)
    local spawned = 0
    modules.GameMode.IsAirborne = yes
    modules.Airborne = { SpawnAttacker = function()
        spawned += 1
        b.player.inVehicle = true
        b.player.soldier = { worldTransform = { trans = vector.create(0, 0, 0) }, ApplyCustomization = function(_, customization)
            check(spawned == 1, 'customization follows native spawn')
            check(customization.weapons[1].weapon ~= gun, 'native spawn default replaced')
            applied += 1
        end }
        return true
    end }
    b.ResetLife = function() check(applied == 1, 'combat reset follows legal loadout application') end
    settings.EnableAssaultRifles = false
    local spawner = host.require('BotSpawner')
    check(spawner.SpawnSteps(b) and b.pendingLoadout == nil and applied == 1, 'native infantry spawn integration')
    host.Settings = nil
    check(not spawner.SpawnSteps(b) and spawned == 1, 'unavailable rules block soldier creation')
end
print('PASS actual infantry spawn sequence and fail-closed deployment on both teams')

local function vehicleCase(kind, team, disableDuringWait)
    local rules = boot()
    local gun = weapon('crew/gun', 6)
    local class = kind == 'plane' and 'Pilot' or 'Tanker'
    kit('Gameplay/Kits/' .. (class == 'Pilot' and 'UKPilot' or 'UKTanker'), { [0] = { gun } })
    local b = bot(team)
    players = { b.player }
    local bundle = kind == 'plane' and 'vehicles/Vehicle_Airplane_Spitfire' or 'vehicles/Vehicle_Tank_Test'
    local spawner = { uniqueId = 1, isValid = true, offersVehicles = true, canGiveVehicle = true,
        vehicleReady = true, team = team, isEnabled = true, GetVehicleBundles = function() return { bundle } end }
    spawners = { spawner }
    local deploys = host.require('TankDeploys')
    deploys.Reset()
    deploys.Update(6)
    check(deploys.Wanted(b, yes), 'crew deploy wanted')
    check(deploys.Begin(b), 'crew deploy begins ' .. class)
    if disableDuringWait then settings['Kit' .. classes[class] .. 'Enabled'] = false
    else settings.EnableSubMachineGun = false end
    rules.Reset() -- same-map next round must invalidate a reservation's old rules too
    local success = deploys.Continue(b, 5)
    if disableDuringWait then
        check(not success and not b.tankDeploy and not b.player.soldier and not spawner.reservedBy, 'newly disabled crew cancels reservation')
    else
        check(success and b.kitClass == class and applied == 1, 'crew loadout applied after native spawn')
        check(b.loadoutNames[0]:find('NoPrimaryWeapon'), 'crew default weapon cleared after rule update')
    end
    settings['Kit' .. classes[class] .. 'Enabled'] = false
    check(not deploys.Begin(bot(team)), 'disabled crew cannot begin new deploy')
end
for _, kind in ipairs({ 'tank', 'plane' }) do
    for team = 1, 2 do
        vehicleCase(kind, team, false)
        vehicleCase(kind, team, true)
    end
end
print('PASS tanker and pilot inventory, both teams and rule changes during bundle loading')

do
    local rules = boot()
    settings.EnableShotguns = nil
    check(rules.Get() == nil and rules.Get() == nil and warnings == 1, 'incomplete settings pause deployment with one warning')
    defaults()
    check(rules.Get() ~= nil, 'settings recover')
    host.Settings = nil
    check(rules.Get() == nil and warnings == 2, 'missing Settings API cannot reuse stale permissive rules')
    host.Settings = { Get = function() error('unavailable') end }
    check(rules.Get() == nil, 'reflection errors contained')
    host.Settings.Get = function() return settings end
    groups = {}
    rules.Reset()
    check(rules.Get() == nil, 'missing dependency database pauses deployment')
    weapon('new/level', 15)
    check(rules.Get() ~= nil, 'database can load later')
    local melee = host.require('Melee')
    check(not melee.TryAttack({ rulesMelee = false }), 'disabled melee input suppressed')
    check(not melee.TryFirestormAttack({ rulesMelee = false }), 'disabled Firestorm melee input suppressed')
    local weaponModule = host.require('Weapon')
    local action = { selectWeapon = 0 }
    local combat = { primaryCheckTimer = 0 }
    local soldier = { isValid = true, weaponsComponent = { currentWeaponSlot = 7, weapons = {} } }
    weaponModule.EnsurePrimary({}, combat, soldier, action, 1, false)
    check(action.selectWeapon == 0, 'no switching to empty firearm slots')
end
print('PASS missing APIs, delayed assets, melee input and empty firearm handling')
print(string.format('PASS %d server equipment assertions', count))
