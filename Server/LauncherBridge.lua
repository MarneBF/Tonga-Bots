-- Local launcher IPC. File is scoped by TONGA to this plugin's data directory.
-- No console/chat forwarding and no network listener. Every batch is validated
-- before mutation. A fresh read request leases the following apply for 5 seconds.
local Behavior = require('Behavior')
local Commands = require('Commands')
local Bridge = {}
local requestFile, responseFile = "tpv-request.txt", "tpv-response.txt"
local ticket, expires, now, elapsed = nil, 0, 0, 0
local installed = false
local BotManager = nil
local scopes = { all = "all", team1 = 1, team2 = 2 }

local function snapshot()
    local lines = {}
    for _, key in ipairs(Behavior.Keys) do
        table.insert(lines, "global." .. key .. "=" .. tostring(Behavior.Value("global", key)))
        for team = 1, 2 do
            table.insert(lines, "team" .. team .. "." .. key .. "=" .. tostring(Behavior.Value(team, key)))
        end
    end
    return table.concat(lines, "\n") .. "\n"
end

local function respond(id, status, payload)
    local body = status ~= "ok" and "" or (payload or snapshot())
    File:Write(responseFile, "TPV1 " .. id .. " " .. status .. "\n" .. body)
end

local function hex(text)
    return (tostring(text):gsub(".", function(character)
        return string.format("%02x", string.byte(character))
    end))
end

local function botList()
    local lines = {}
    for _, bot in ipairs(BotManager.GetBots()) do
        if bot:IsValid() and bot.player and bot.player.id ~= nil then
            table.insert(lines, string.format("bot|%d|%d|%s", bot.player.id, bot.player.teamId, hex(bot.name or bot.player.name)))
        end
    end
    return #lines > 0 and (table.concat(lines, "\n") .. "\n") or "empty\n"
end

local function applyBotControl(id, lines)
    if #lines ~= 2 then
        respond(id, "error")
        return
    end
    if lines[2] == "list" then
        local payload = botList()
        if payload == "empty\n" then payload = "" end
        respond(id, "ok", payload)
        return
    end
    -- Only the original single-argument form addresses a specific bot by ID.
    local botId = tonumber(lines[2]:match("^remove%s+(%d+)$") or "")
    if botId then
        if BotManager.RemoveById(botId) then
            respond(id, "ok", "removed=1\n")
        else
            respond(id, "error")
        end
        return
    end
    local action, first, second = lines[2]:match("^(%a+)%s+(%d+)%s+([012])$")
    local count, team = tonumber(first), tonumber(second)
    if not count or count < 1 or count > 32 then
        respond(id, "error")
        return
    end
    if action == "add" then
        local targetTeam = team
        if team == 0 then targetTeam = nil end
        local added = BotManager.QueueManualAdd(count, targetTeam)
        respond(id, "ok", "added=" .. tostring(added) .. "\n")
        return
    end
    if action == "remove" then
        local removed, team1, team2 = BotManager.RemoveCount(count, team)
        respond(id, "ok", string.format("removed=%d|%d|%d\n", removed, team1, team2))
        return
    end
    respond(id, "error")
end

function Bridge.Update(deltaTime)
    now += deltaTime
    elapsed += deltaTime
    if elapsed < 0.25 then return end
    elapsed = 0
    local changed = Commands.BeginLauncherSession()
    if changed == nil then return end
    if changed then ticket, expires = nil, 0 end
    local raw = File:Read(requestFile)
    if not raw then return end
    File:Delete(requestFile) -- Consume once, including malformed/replayed requests.
    if #raw > 16384 then return end
    local lines = {}
    for line in raw:gmatch("[^\r\n]+") do table.insert(lines, line) end
    local id, op, lease = (lines[1] or ""):match("^TPV1 (%x+) (%a+)%s*(%x*)$")
    if not id or #id ~= 32 then return end
    if op == "probe" and lease == "" and #lines == 1 then
        ticket, expires = id, now + 5
        respond(id, "ok")
        return
    end
    if lease ~= ticket or now > expires or ticket == nil then
        respond(id, "error")
        return
    end
    ticket = nil
    if op == "bots" then
        applyBotControl(id, lines)
        return
    end
    if op ~= "apply" or #lines < 2 or #lines > 21 then
        respond(id, "error")
        return
    end
    local updates, seen = {}, {}
    for index = 2, #lines do
        local scope, key, value = lines[index]:match("^(%w+)%.(%w+)=(%S+)$")
        local canonical = key and Behavior.Key(key)
        local parsed = canonical and value and Behavior.Parse(canonical, value)
        local name = scope and key and scope .. "." .. key
        if not scope or not scopes[scope] or canonical ~= key or parsed == nil or seen[name] then
            respond(id, "error")
            return
        end
        seen[name] = true
        table.insert(updates, { scope = scopes[scope], key = key, value = parsed })
    end
    -- Keep a rollback copy if persistence reports an error.
    local backup = {}
    for _, key in ipairs(Behavior.Keys) do
        backup[key] = { global = Behavior.Value("global", key),
            one = Behavior.Override(1, key), two = Behavior.Override(2, key) }
    end
    local ok = pcall(function()
        for _, update in ipairs(updates) do Behavior.Set(update.scope, update.key, update.value) end
        Commands.SaveBehavior() -- Refreshes all profiles and persists once for the entire batch.
    end)
    if not ok then
        for key, value in pairs(backup) do
            Behavior.Set("global", key, value.global)
            Behavior.Set(1, key, value.one)
            Behavior.Set(2, key, value.two)
        end
        Behavior.Refresh()
    end
    respond(id, ok and "ok" or "error")
end

function Bridge.Install(botManager)
    if installed then return end
    if not botManager then return end
    BotManager = botManager
    installed = true
    File:Delete(requestFile) -- Never run an old launcher request at plugin startup.
    Events:Subscribe("UpdateManager:Update", function(deltaTime, pass)
        if pass == UpdatePass.UpdatePass_PreSim then Bridge.Update(deltaTime) end
    end)
end

return Bridge
