-- Read the same SyncedBFSettings and GUID dependencies as BFV's native loadout validator.
-- Only plain Lua data survives a level change. No launcher files or network bridge are involved.

local Log = require('Log')

local ServerRules = {}
local CATEGORY_FIELDS = {
    'EnableMeleeWeapons', 'EnableShotguns', 'EnableHandguns', 'EnableExplosives',
    'EnableLightMachineGun', 'EnableSubMachineGun', 'EnableSemiAutoRifle', 'EnableSingleActionRifle',
    'EnableGadgets', 'EnableWeaponsForAll', 'EnableBoltActionCarbines', 'EnablePistolCarbines',
    'EnableMediumMachineGuns', 'EnableAntiMaterielRifles', 'EnableAssaultRifles', 'EnableSelfLoadingRifles',
    'EnableAntiVehicleLaunchers', 'EnableAntiInfantryLaunchers', 'EnableAmmoSupplyGadgets',
    'EnableHealingSupplyGadgets', 'EnableSelfHealGadgets', 'EnableHandGrenades', 'EnableBuildTools',
    'EnableReinforcementGadget',
}
local KIT_FIELDS = { Assault = 'Kit1Enabled', Medic = 'Kit2Enabled', Support = 'Kit3Enabled', Recon = 'Kit4Enabled',
    Tanker = 'Kit5Enabled', Pilot = 'Kit6Enabled' }
local dependencies, incompatible, current = nil, nil, nil
local revision, warned = 0, false

local function guid(value)
    return tostring(value):lower():gsub('[{}%-]', '')
end

local function readDatabase()
    local container = ResourceManager:SearchForDataContainer('GameConfigurations/CustomGamesWeaponSettings')
    if not container or not container:Is('CustomGamesWeaponSettingsAsset') then
        return false
    end
    local rules = CustomGamesWeaponSettingsAsset(container).WeaponSettings
    if not rules or #rules == 0 then
        return false
    end
    local byGuid, conflicts = {}, {}
    for _, raw in ipairs(rules) do
        local rule = CustomGamesWeaponSetting(raw)
        local entry = { category = rule.Dependency, inverted = rule.InvertedDependency, additional = {} }
        for _, rawExtra in ipairs(rule.AdditionalDependencies or {}) do
            local extra = UnlockDependency(rawExtra)
            local any = {}
            for _, category in ipairs(extra.DependsOnAnyOfThese or {}) do
                table.insert(any, category)
            end
            local key = guid(extra.WeaponUnlockGuids)
            entry.additional[key] = entry.additional[key] or {}
            table.insert(entry.additional[key], any)
        end
        for _, id in ipairs(rule.WeaponUnlockGuids or {}) do
            local key = guid(id)
            byGuid[key] = byGuid[key] or entry
        end
        for _, id in ipairs(rule.IncompatibleWeaponUnlockGuids or {}) do
            local key = guid(id)
            conflicts[key] = conflicts[key] or {}
            table.insert(conflicts[key], rule.Dependency)
        end
    end
    dependencies, incompatible = byGuid, conflicts
    return true
end

local function categoryEnabled(snapshot, category)
    if category == 25 then -- WeaponCategorySetting_AlwaysAvailable
        return true
    end
    local field = CATEGORY_FIELDS[category]
    return field ~= nil and snapshot[field] == true
end

function ServerRules.Reset()
    dependencies, incompatible, current = nil, nil, nil
    warned = false
    revision += 1
end

-- Read only the engine's applied settings at deployment. Launcher drafts take effect on the next round.
-- Never replace a living bot's equipment just because a saved setting changed.
function ServerRules.Get()
    local ok, snapshot = pcall(function()
        if not Settings or not Settings.Get then
            return nil
        end
        local settings = Settings.Get('SyncedBFSettings')
        if not settings or not dependencies and not readDatabase() then
            return nil
        end
        local values = {}
        for _, field in ipairs(CATEGORY_FIELDS) do
            local value = settings[field]
            if type(value) ~= 'boolean' then
                return nil
            end
            values[field] = value
        end
        for _, field in pairs(KIT_FIELDS) do
            local value = settings[field]
            if type(value) ~= 'boolean' then
                return nil
            end
            values[field] = value
        end
        return values
    end)
    if not ok or not snapshot then
        current = nil
        if not warned then
            warned = true
            Log.Warn('Server equipment rules unavailable. Bot deployment waits for SyncedBFSettings and weapon dependencies.')
        end
        return nil
    end
    local changed = current == nil
    for field, value in pairs(snapshot) do
        changed = changed or current[field] ~= value
    end
    if changed then
        revision += 1
        snapshot.revision, snapshot.allowed = revision, {}
        current = snapshot
    end
    warned = false
    return current
end

function ServerRules.KitAllowed(snapshot, class)
    local field = KIT_FIELDS[class]
    return snapshot ~= nil and (field == nil or snapshot[field] == true)
end

function ServerRules.WeaponAllowed(snapshot, weapon)
    if not snapshot or not weapon or not dependencies then
        return false
    end
    local id = weapon.instanceGuid
    if not id then
        return false
    end
    local key = guid(id)
    local cached = snapshot.allowed[key]
    if cached ~= nil then
        return cached
    end
    -- Native validator 0x1409E71C0 uses the first matching group, then checks every incompatible group.
    local allowed = true
    local rule = dependencies[key]
    if rule and rule.category ~= 25 then
        allowed = categoryEnabled(snapshot, rule.category)
            and not (rule.inverted ~= 0 and categoryEnabled(snapshot, rule.inverted))
        for _, any in ipairs(rule.additional[key] or {}) do
            local enabled = false
            for _, category in ipairs(any) do
                enabled = enabled or categoryEnabled(snapshot, category)
            end
            allowed = allowed and enabled
        end
    end
    if allowed then
        for _, category in ipairs(incompatible[key] or {}) do
            if category ~= 25 and categoryEnabled(snapshot, category) then
                allowed = false
                break
            end
        end
    end
    snapshot.allowed[key] = allowed
    return allowed
end

return ServerRules
