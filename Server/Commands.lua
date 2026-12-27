-- Chat commands (!bots ...). They never show in public chat.
-- Settings changed here are saved to plugins\Tonga-Bots\data\settings.txt and loaded again at the next start, over
-- Shared/Config.lua's values.

local Behavior = require('Behavior')
local Config = require('../Shared/Config')
local Log = require('Log')
local Report = require('Report')
local Reinforcements = require('Objectives/Reinforcements')

local Commands = {}

local PREFIX = "!bots"
local SETTINGS_FILE = "settings.txt"

local BotManager = nil
local defaults = {} -- setting name -> Config.lua's value (only the plain ones: numbers, true / false, text)
local names = {}    -- setting names, sorted

local function reply(player, message)
    player:SendMessage("[Tonga-Bots] " .. message)
end

local function show(value)
    return type(value) == "string" and string.format("%q", value) or tostring(value)
end

-- Short names players can type instead of the setting's own ("!bots set amount 20").
local aliases = { amount = "AutoBotCount" }

-- The setting called `name` (any case, or an alias), or nil.
local function findSetting(name)
    name = aliases[name:lower()] or name
    for _, key in ipairs(names) do
        if key:lower() == name:lower() then
            return key
        end
    end
    return nil
end

local MIN_NUMBER = {
    BotWorkBudgetMs = 1,
    SummaryPeriod = 1,
    SquadSize = 1,
    MaxSquads = 1,
}

local function unquote(text)
    local inner = text:match('^"(.*)"$')
    if not inner then
        return text
    end
    return (inner:gsub("\\(.)", function(c)
        if c == "n" then
            return "\n"
        elseif c == "r" then
            return "\r"
        elseif c == "t" then
            return "\t"
        elseif c == "\\" or c == '"' or c == "'" then
            return c
        end
        return "\\" .. c
    end))
end

-- `text` as a value of the setting's type, or nil when it isn't one. Text in double quotes is unescaped to match %q.
local function parse(key, text)
    if Behavior.Key(key) then
        return Behavior.Parse(key, unquote(text))
    end
    if key == "NavMapExport" then
        local lower = unquote(text):lower()
        if lower == "auto" then
            return "auto"
        end
        local off = ({ ["false"] = false, off = false, no = false, ["0"] = false })[lower]
        if off == false then
            return false
        end
        return nil
    end
    local current = defaults[key]
    if key == "AutoBotCount" then -- "auto" or a count
        local clean = unquote(text)
        local number = tonumber(clean)
        return clean:lower() == "auto" and "auto" or (number and number >= 0 and math.floor(number)) or nil
    end
    if type(current) == "string" then
        return unquote(text)
    elseif type(current) == "boolean" then
        return ({ ["true"] = true, on = true, yes = true, ["1"] = true, ["false"] = false, off = false, no = false, ["0"] = false })[text:lower()]
    end
    local number = tonumber(text)
    local minValue = MIN_NUMBER[key] or 0
    return (number and number >= minValue) and number or nil
end

local function save()
    Behavior.Refresh()
    local lines = {}
    for _, key in ipairs(names) do
        if Config[key] ~= defaults[key] then
            table.insert(lines, key .. " " .. show(Config[key]))
        end
        if Behavior.Key(key) then
            for team = 1, 2 do
                local value = Behavior.Override(team, key)
                if value ~= nil then
                    table.insert(lines, "team" .. team .. "." .. key .. " " .. show(value))
                end
            end
        end
    end
    if #lines == 0 then
        File:Delete(SETTINGS_FILE)
    else
        File:Write(SETTINGS_FILE, table.concat(lines, "\n") .. "\n")
    end
end

local function load()
    local text = File:Read(SETTINGS_FILE)
    if not text then
        return
    end
    for line in text:gmatch("[^\r\n]+") do
        local name, raw = line:match("^%s*(%S+)%s+(.-)%s*$")
        local team, field = (name or ""):match("^team([12])%.(.+)$")
        local key = team and Behavior.Key(field) or (name and findSetting(name))
        local value = key and parse(key, raw)
        if value ~= nil then
            if team then
                Behavior.Set(tonumber(team), key, value)
            else
                Config[key] = value
            end
            Log.Notice(string.format("setting %s = %s (from data\\%s)", name, show(value), SETTINGS_FILE))
        else
            Log.Warn(string.format("data\\%s: ignored line \"%s\"", SETTINGS_FILE, line))
        end
    end
end

-- Config.Admins empty: anyone. Otherwise only the players named there.
local function isAdmin(player)
    if #Config.Admins == 0 then
        return true
    end
    for _, name in ipairs(Config.Admins) do
        if name:lower() == tostring(player.name):lower() then
            return true
        end
    end
    return false
end

local commands = {}
local adminOnly = { set = true, reset = true, add = true, kickall = true, callin = true }

function commands.report(player, args)
    Report.Save(player, args)
end

function commands.perf(player)
    Report.Perf(player)
end

function commands.callin(player, args)
    reply(player, Reinforcements.Command(player, args))
end

function commands.settings(player)
    local line = {}
    for _, key in ipairs(names) do
        table.insert(line, key .. " " .. show(Config[key]))
        if #line == 4 then
            reply(player, table.concat(line, ", "))
            line = {}
        end
    end
    if #line > 0 then
        reply(player, table.concat(line, ", "))
    end
end

function commands.set(player, args)
    local name, raw = args:match("^(%S+)%s+(.+)$")
    local key = name and findSetting(name)
    if not key then
        reply(player, "usage: " .. PREFIX .. " set <setting> <value> - " .. PREFIX .. " settings lists them")
        return
    end
    local value = parse(key, raw)
    if value == nil then
        local hint
        if Behavior.Key(key) then
            hint = Behavior.Hint(key)
        elseif key == "AutoBotCount" then
            hint = "auto or a number, 0 or more"
        elseif key == "NavMapExport" then
            hint = 'false or "auto"'
        elseif MIN_NUMBER[key] then
            hint = string.format("a number, %g or more", MIN_NUMBER[key])
        elseif type(defaults[key]) == "boolean" then
            hint = "true or false"
        elseif type(defaults[key]) == "number" then
            hint = "a number, 0 or more"
        else
            hint = "text"
        end
        reply(player, string.format("%s takes %s", key, hint))
        return
    end
    Config[key] = value
    save()
    Log.Notice(string.format("%s set %s = %s", tostring(player.name), key, show(value)))
    if key == "AutoBotCount" then
        local count = BotManager.ApplyAutoBotCount()
        local now = #BotManager.GetBots()
        reply(player, string.format("AutoBotCount = %s: %d bots wanted, %d now%s", show(value), count, now,
            count > now and " - adding the rest" or count < now and (Config.BotsMakeRoomForHumans
                and " - the extra ones leave one at a time" or " - BotsMakeRoomForHumans is off, so " .. PREFIX .. " kickall to clear them") or ""))
    else
        reply(player, key .. " = " .. show(value))
    end
end

function commands.reset(player, args)
    local key = findSetting(args)
    if args:lower() == "all" then
        for _, k in ipairs(names) do
            Behavior.Set("all", k, defaults[k])
        end
    elseif key then
        Config[key] = defaults[key]
    else
        reply(player, "usage: " .. PREFIX .. " reset <setting> | all")
        return
    end
    save()
    if key == "AutoBotCount" or args:lower() == "all" then
        BotManager.ApplyAutoBotCount()
    end
    Log.Notice(string.format("%s reset %s", tostring(player.name), key or "all settings"))
    reply(player, key and (key .. " = " .. show(Config[key])) or "all settings back to Config.lua's")
end

-- Behavior views are public, writes use exactly the same permissions as !bots set.
local scopes = { all = "all", global = "global", team1 = 1, team2 = 2, ["1"] = 1, ["2"] = 2 }
local function behaviorHelp(player)
    reply(player, "!bots behavior settings [global|team1|team2|all] | get <scope> <key>")
    reply(player, "!bots behavior set <scope> <key> <value> | reset <scope> [key|all]")
    reply(player, "global keeps team overrides, all clears them, team1/2 override (*). Sliders 0-100, normal 50.")
    reply(player, Behavior.Sliders)
    reply(player, "respawn/giveup: seconds | spawn: 0..1 | order: objective/roam/stop")
end

local function behaviorSettings(player, scope, key)
    local list = {}
    local label = type(scope) == "number" and "team" .. scope or "global"
    for _, k in ipairs(Behavior.Keys) do
        if not key or k == key then
            local own = type(scope) == "number" and Behavior.Override(scope, k) ~= nil
            table.insert(list, k .. (own and "*" or "") .. "=" .. show(Behavior.Value(scope, k)))
            if #list == 3 then
                reply(player, label .. " " .. table.concat(list, ", "))
                list = {}
            end
        end
    end
    if #list > 0 then
        reply(player, label .. " " .. table.concat(list, ", "))
    end
end

function commands.behavior(player, args)
    local action, target, name, raw = args:lower():match("^(%S*)%s*(%S*)%s*(%S*)%s*(.-)$")
    if action == "" or action == "help" then
        behaviorHelp(player)
        return
    end
    local scope = scopes[target]
    if action == "settings" and target == "" then
        scope = "global"
    end
    if not scope then
        reply(player, "scope: global | all | team1 | team2")
        return
    end
    local key = Behavior.Key(name)
    local reset = action == "reset"
    local entire = reset and (name == "" or name == "all")
    if (action == "settings" and name == "") or (action == "get" and key and raw == "") then
        if scope == "all" then
            behaviorSettings(player, "global", key)
            behaviorSettings(player, 1, key)
            behaviorSettings(player, 2, key)
        else
            behaviorSettings(player, scope, key)
        end
        return
    end
    if not ((action == "set" and key) or (reset and (entire or key) and raw == "")) then
        reply(player, "unknown behavior or invalid syntax - !bots behavior help")
        return
    end
    if not isAdmin(player) then
        reply(player, "only the server's admins (Admins in Config.lua) can do that")
        return
    end
    local value
    if not reset then
        value = parse(key, raw)
        if value == nil then
            reply(player, key .. " takes " .. Behavior.Hint(key))
            return
        end
    end
    for _, k in ipairs(Behavior.Keys) do
        if entire or k == key then
            if reset then
                value = type(scope) ~= "number" and defaults[k] or nil
            end
            Behavior.Set(scope, k, value)
        end
    end
    save()
    local message = "behavior " .. action .. " " .. target .. " " .. (key or "all")
    if key then
        message ..= " = " .. show(Behavior.Value(scope, key))
    end
    Log.Notice(tostring(player.name) .. " " .. message)
    reply(player, message)
end

function commands.add(player, args)
    local count, team = args:match("^(%d+)%s*(%d*)$")
    count, team = tonumber(count), tonumber(team)
    if not count or count < 1 or (team and team ~= 1 and team ~= 2) then
        reply(player, "usage: " .. PREFIX .. " add <count> [team 1 or 2]")
        return
    end
    local added = BotManager.QueueManualAdd(count, team)
    if added == 0 then
        reply(player, string.format("already at MaxBots (%d)", Config.MaxBots))
        return
    end
    reply(player, string.format("%d bot(s) joining one at a time - automatic population target updated", added))
end

function commands.kickall(player)
    BotManager.StopAutoBots()
    local removed = BotManager.RemoveAll()
    Log.Notice(string.format("%s removed all bots", tostring(player.name)))
    reply(player, string.format("%s bot(s) removed - they come back on the next map (or %s add)", tostring(removed or "all"), PREFIX))
end

function commands.help(player)
    reply(player, PREFIX .. " report <what happened> | perf | settings | behavior help")
    if isAdmin(player) then
        reply(player, PREFIX .. " set amount <count|auto> | set <setting> <value> | reset <setting|all> | add <count> [team] | kickall | callin [supply|smoke|arty|vehicle|v1]")
    end
end

function Commands.Install(botManager)
    BotManager = botManager
    for key, value in pairs(Config) do
        local kind = type(value)
        if kind == "number" or kind == "boolean" or kind == "string" then
            defaults[key] = value
            table.insert(names, key)
        end
    end
    table.sort(names)
    load()
    Commands.BeginLauncherSession()
    Behavior.Refresh()

    Events:Subscribe("Player:Chat", function(player, channel, text)
        local command, word, args = text:match("^%s*(%S+)%s*(%S*)%s*(.-)%s*$")
        if not command or command:lower() ~= PREFIX then
            return nil
        end
        word = (word or ""):lower()
        local handler = commands[word] or commands.help
        if adminOnly[word] and not isAdmin(player) then
            reply(player, "only the server's admins (Admins in Config.lua) can do that")
        else
            handler(player, args or "")
        end
        return false
    end)
end

-- Trusted local launcher bridge shares the same persistence path as chat changes.
function Commands.SaveBehavior()
    save()
end

-- A launcher lifetime resets only the 20 behavior settings, once per instance.
-- The receipt survives plugin reloads so changes made within the same launcher remain usable.
local launcherSession = nil
function Commands.BeginLauncherSession()
    local raw = File:Read("tpv-launch-session.txt")
    local id = raw and raw:match("^TPV1 (%x+)\n$")
    if not id or #id ~= 32 or raw == launcherSession then return false end
    if File:Read("tpv-active-session.txt") == raw then
        launcherSession = raw
        return false
    end
    local backup = {}
    for _, key in ipairs(Behavior.Keys) do
        backup[key] = { global = Behavior.Value("global", key),
            one = Behavior.Override(1, key), two = Behavior.Override(2, key) }
    end
    local ok = pcall(function()
        for _, key in ipairs(Behavior.Keys) do
            Behavior.Set("all", key, Behavior.Default(key))
        end
        save()
        File:Write("tpv-active-session.txt", raw)
    end)
    if not ok then
        for key, value in pairs(backup) do
            Behavior.Set("global", key, value.global)
            Behavior.Set(1, key, value.one)
            Behavior.Set(2, key, value.two)
        end
        Behavior.Refresh()
        Log.Warn("launcher behavior reset could not be saved; retrying next tick")
        return nil
    end
    launcherSession = raw
    Log.Notice("launcher restarted: all 20 behavior settings restored to upstream defaults")
    return true
end

return Commands
