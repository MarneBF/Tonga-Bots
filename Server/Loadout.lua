-- Build a complete legal loadout before deployment, then replace defaults explicitly, including empty slots.
local Config = require('../Shared/Config')
local ServerRules = require('ServerRules')
local Log = require('Log')

local Loadout = {}
local EMPTY_NAMES = { [0] = 'NoPrimaryWeapon', [1] = 'NoSecondaryWeapon', [2] = 'NoGadget1',
    [5] = 'NoGadget2', [6] = 'NoGrenadeWeapon', [7] = 'NoMeleeWeapon' }

local function usable(weapon)
    local name = tostring(weapon.Name)
    return not name:find('Z_Obsolete', 1, true) and not name:find('/BF1_', 1, true)
end

local function emptyWeapon(slot, snapshot)
    local name = 'Gameplay/Weapons/Common/' .. (EMPTY_NAMES[slot] or 'NoGadget1')
    local raw = ResourceManager:SearchForDataContainer(name)
    if raw and raw:Is('SoldierWeaponUnlockAsset') then
        local weapon = SoldierWeaponUnlockAsset(raw)
        if ServerRules.WeaponAllowed(snapshot, weapon) then
            return weapon
        end
    end
    return nil
end

local function pickOption(options, class, slot, randomize)
    if not randomize then
        return options[1]
    end
    if slot == 2 then
        local notAir = {}
        for _, weapon in ipairs(options) do
            if not tostring(weapon.Name):find('AntiAir', 1, true) then
                table.insert(notAir, weapon)
            end
        end
        if #notAir > 0 then
            options = notAir
        end
    elseif slot == 5 then
        local roll = math.random(0, 2)
        local prefer = (class == 'Assault' or class == 'Support') and roll == 0 and 'AntiTank_Mine'
            or class == 'Assault' and roll == 1 and 'LungeMine'
            or class == 'Recon' and roll ~= 2 and 'SpawnBeacon' or nil
        local preferred = {}
        for _, weapon in ipairs(options) do
            if prefer and tostring(weapon.Name):find(prefer, 1, true) then
                table.insert(preferred, weapon)
            end
        end
        if #preferred > 0 then
            options = preferred
        end
    end
    return options[math.random(#options)]
end

function Loadout.Build(kit, class, firestorm, snapshot)
    if not snapshot then
        return nil
    end
    local customization = CustomizeSoldierData()
    local randomized = { [7] = true }
    for _, slot in ipairs(Config.LoadoutSlots) do
        randomized[slot] = true
    end
    local names, summary = {}, {}
    local parts = kit.WeaponTable and kit.WeaponTable.UnlockParts
    if not parts or #parts == 0 then
        return nil
    end
    for index, part in ipairs(parts) do
        local slot = index - 1
        local options, empty = {}, nil
        local hasWeapon = false
        for _, raw in ipairs(part.SelectableUnlocks or {}) do
            if raw:Is('SoldierWeaponUnlockAsset') then
                hasWeapon = true
                local weapon = SoldierWeaponUnlockAsset(raw)
                if usable(weapon) and ServerRules.WeaponAllowed(snapshot, weapon) then
                    local name = tostring(weapon.Name)
                    if (name:match('[^/]+$') or ''):find('^No') then
                        empty = empty or weapon
                    elseif not firestorm or slot == 7 then
                        table.insert(options, weapon)
                    end
                end
            end
        end
        if hasWeapon then
            local pick = nil
            if #options > 0 then
                pick = pickOption(options, class, slot, randomized[slot] == true)
            end
            pick = pick or empty or emptyWeapon(slot, snapshot)
            if not pick then
                Log.Limited('rules empty slot', 'No legal equipment or empty placeholder for slot ' .. slot .. '. Deployment waits.')
                return nil
            end
            local entry = UnlockWeaponAndSlot()
            entry.slot, entry.weapon = slot, pick
            customization.weapons:add(entry)
            names[slot] = tostring(pick.Name)
            table.insert(summary, slot .. ':' .. (names[slot]:match('[^/]+$') or '?'))
        end
    end
    -- ApplyCustomization in V9 ignores removeAllExistingWeapons and activeSlot. The explicit No... entries matter.
    customization.activeSlot = firestorm and WeaponSlot.WeaponSlot_7 or WeaponSlot.WeaponSlot_0
    return { customization = customization, names = names, summary = table.concat(summary, ' '),
        snapshot = snapshot, kit = kit, class = class, firestorm = firestorm }
end

function Loadout.Apply(bot, soldier, plan)
    soldier:ApplyCustomization(plan.customization)
    bot.loadoutNames = plan.names
    local melee = plan.names[7]
    bot.rulesMelee = melee ~= nil and not (melee:match('[^/]+$') or ''):find('^No')
end

return Loadout
