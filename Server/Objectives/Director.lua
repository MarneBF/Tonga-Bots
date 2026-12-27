-- The team director, once a second: which flag each bot goes for, so a team spreads over the flags, guards up to a
-- third of its bots on held flags, and keeps attackers on a flag while they make progress. Applied via Conquest.Choose.

local Behavior = require('../Behavior')
local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Points = require('Points')
local SquadLead = require('SquadLead')
local Perception = require('../Combat/Perception')
local Vehicles = require('../Vehicles')

local Director = {}

local PERIOD = 1.0
local LOG_PERIOD = 30.0

local timer = 0.0
local logTimer = 0.0

function Director.Reset()
    timer = 0.0
    logTimer = 0.0
end

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local function clearAll(bots)
    for _, bot in ipairs(bots) do
        if bot.objective then
            bot.objective.directorKey = nil
        end
    end
end

local function capturing(unit, point, team)
    return point and not Points.Secured(point, team) and Points.IsCapturable(point)
        and Points.IsInside(point, unit.bot.player)
end

local function trackAttack(unit, point)
    local o = unit.bot.objective
    local changed = o.directorKey ~= point.key or o.directorRole ~= 1
    if changed then
        o.directorKey = point.key
        o.directorRole = 1
        Stats.Add("directorAssignments")
    end
    local distance = flat(point.position, unit.position)
    if changed or distance < o.directorBest - 10 then
        o.directorBest = distance
        o.directorProgressAt = Clock.now
    end
end

local function updateTeam(team, units, objectives, logNow)
    local profile = Behavior.For(team)
    local nf = #objectives
    local counts, guards = {}, {}
    local hostile = 0
    for f = 1, nf do
        counts[f], guards[f] = 0, 0
        if not Points.Secured(objectives[f], team) then
            hostile += 1
        end
    end
    local function indexOf(key)
        for f = 1, nf do
            if objectives[f].key == key then
                return f
            end
        end
        return nil
    end
    local function held(f)
        return Points.Secured(objectives[f], team)
    end
    local function contested(f)
        return objectives[f].contested
    end
    local heldCount = nf - hostile
    -- Identify the frontline held flag nearest the lone hostile objective when hostile == 1 and heldCount >= 1
    -- (Conquest single-flag stalemate: avoid dumping 16-20 attackers into one meatgrinder tunnel while under-guarding the frontline).
    local singleFrontHeld = nil
    if hostile == 1 and heldCount >= 1 then
        local enemyIdx = nil
        for f = 1, nf do
            if not held(f) then
                enemyIdx = f
                break
            end
        end
        if enemyIdx then
            local bestD = math.huge
            for f = 1, nf do
                if held(f) then
                    local d = flat(objectives[f].position, objectives[enemyIdx].position)
                    if d < bestD then
                        bestD = d
                        singleFrontHeld = f
                    end
                end
            end
        end
    end
    local function guardCap(f)
        local cap = objectives[f].maxCapture + math.round(profile.defense * 2)
        if singleFrontHeld and f == singleFrontHeld then
            return math.max(cap, 8)
        end
        return contested(f) and math.max(cap, 6) or math.min(cap, 4 + math.round(profile.defense * 2))
    end
    local n = #units

    if hostile == 0 then
        -- Everything held: patrol, spread evenly (the nearest flag with the fewest so far).
        for _, u in ipairs(units) do
            local o = u.bot.objective
            local keep = indexOf(o.directorKey)
            local best, bestScore = 1, math.huge
            for f = 1, nf do
                local score = flat(objectives[f].position, u.position) + counts[f] * 200 - (f == keep and 60 or 0)
                if score < bestScore then
                    best, bestScore = f, score
                end
            end
            o.directorKey = objectives[best].key
            o.directorRole = 3
            counts[best] += 1
        end
    else
        -- Guards: keep posted guards on flags still held (within the caps), then fill contested / nearby held flags.
        -- On a single-hostile Conquest front (heldCount >= 1), cap the assault blob so excess bots screen the frontline flag.
        local budget = math.min(n // 3, n - 1)
        if singleFrontHeld and n >= 12 then
            local maxAssault = math.max(10, math.min(13, math.ceil(n * 0.52)))
            budget = math.min(n - 1, math.max(budget, n - maxAssault))
        end
        budget = math.clamp(budget + math.round(profile.guardDelta * n), 0, n - 1)
        for _, u in ipairs(units) do
            local o = u.bot.objective
            local f = indexOf(o.directorKey)
            -- The soldier may have entered its chosen flag before a new assignment took effect.
            local current = o.flag and o.flag.key and o.flag.key ~= o.directorKey and indexOf(o.flag.key)
            if current and capturing(u, objectives[current], team) then
                u.capture = current
            elseif f and capturing(u, objectives[f], team) then
                u.capture = f
            elseif budget > 0 and o.directorRole == 2 and f and held(f) and guards[f] < guardCap(f) then
                u.used = true
                guards[f] += 1
                counts[f] += 1
                budget -= 1
            end
        end
        while budget > 0 do
            local bestUnit, bestFlag, bestScore = nil, nil, math.huge
            for f = 1, nf do
                if held(f) and guards[f] < guardCap(f) then
                    local maxGuardDist = ((singleFrontHeld and f == singleFrontHeld) and 220 or 150) * (1 + 0.40 * profile.defense)
                    for _, u in ipairs(units) do
                        if not u.used and not u.capture then
                            local d = flat(objectives[f].position, u.position)
                            if d <= maxGuardDist then
                                local score = d - (guards[f] > 0 and 250 or 0) - (contested(f) and 300 or 0)
                                    - ((singleFrontHeld and f == singleFrontHeld) and 180 or 0)
                                if score < bestScore then
                                    bestUnit, bestFlag, bestScore = u, f, score
                                end
                            end
                        end
                    end
                end
            end
            if not bestUnit then
                break
            end
            bestUnit.used = true
            bestUnit.bot.objective.directorKey = objectives[bestFlag].key
            bestUnit.bot.objective.directorRole = 2
            guards[bestFlag] += 1
            counts[bestFlag] += 1
            budget -= 1
        end
        -- Reserve the share for soldiers already capturing before counting those still on the way.
        local attackers = 0
        for _, u in ipairs(units) do
            attackers += u.used and 0 or 1
        end
        local share = hostile > 1 and ((attackers + hostile - 1) // hostile) or (attackers + 1)
        for _, u in ipairs(units) do
            local f = u.capture
            if f and counts[f] < share then
                trackAttack(u, objectives[f])
                u.used = true
                counts[f] += 1
                Stats.Add("directorCaptureKeeps")
            end
        end
        for _, u in ipairs(units) do
            if not u.used then
                local o = u.bot.objective
                local f = indexOf(o.directorKey)
                if f and o.directorRole == 1 and not held(f) then
                    trackAttack(u, objectives[f])
                    local progressing = Clock.now - o.directorProgressAt < 45 * (1 + 0.6 * profile.focus)
                    -- (Inside counts too: a staging flag between sectors isn't capturable, so the capture keep above misses it.)
                    local inside = Points.IsInside(objectives[f], u.bot.player)
                    if counts[f] < share and (hostile == 1 or progressing or inside) then
                        u.used = true
                        counts[f] += 1
                    end
                end
            end
        end
        -- The rest: uncovered hostile flags first, then reinforce; contested, neutral and recently lost flags first.
        for _, u in ipairs(units) do
            if not u.used then
                local o = u.bot.objective
                -- An attacker here was not kept on its flag (no progress for 45 s, or over the share): somewhere else.
                local previous = (o.directorRole == 1 and hostile > 1) and indexOf(o.directorKey) or nil
                local uncovered = false
                for f = 1, nf do
                    uncovered = uncovered or (not held(f) and counts[f] == 0 and f ~= previous)
                end
                local best, bestScore = nil, math.huge
                for f = 1, nf do
                    if not held(f) and f ~= previous and not (uncovered and counts[f] > 0) and counts[f] < share then
                        local retake = Points.RecentlyLost(objectives[f], team)
                        local score = flat(objectives[f].position, u.position) + counts[f] * (retake and 700 or 1400)
                        score -= contested(f) and 350 * (1 + 0.75 * profile.battle - 0.5 * profile.flank) or 0
                        score -= objectives[f].team == 0 and 250 or 0
                        score -= retake and 600 or 0
                        if score < bestScore then
                            best, bestScore = f, score
                        end
                    end
                end
                if not best then
                    -- Every share full: the nearest hostile flag.
                    for f = 1, nf do
                        if not held(f) and (not best or flat(objectives[f].position, u.position) < flat(objectives[best].position, u.position)) then
                            best = f
                        end
                    end
                end
                if best then
                    trackAttack(u, objectives[best])
                    u.used = true
                    counts[best] += 1
                end
            end
        end
    end
    -- Guards defend; the director's word replaces the bot's own garrison draw.
    for _, u in ipairs(units) do
        u.bot.objective.defenderRole = u.bot.objective.directorRole == 2
    end
    if logNow then
        local split = {}
        for f = 1, nf do
            local p = objectives[f]
            local state = held(f) and "held" or p.team == 0 and "neutral" or "enemy"
            if contested(f) then
                state ..= ",contested"
            end
            if Points.RecentlyLost(p, team) then
                state ..= ",lost"
            end
            table.insert(split, string.format("%s(%s)=%d%s", p.name, state, counts[f], guards[f] > 0 and ("/" .. guards[f] .. "g") or ""))
        end
        Log.Limited("director", string.format("director: team %d %d bots, %d to take - %s", team, n, hostile, table.concat(split, " ")))
    end
end

-- Once per simulation tick; runs every PERIOD. bots: the bot list; alive: this tick's soldier snapshot (positions).
function Director.Update(bots, deltaTime, alive)
    timer -= deltaTime
    logTimer -= deltaTime
    if timer > 0 then
        return
    end
    timer = PERIOD
    local objectives = {}
    for _, p in ipairs(Points.List()) do
        if Points.IsCapturable(p) and not Points.IsBase(p) then
            table.insert(objectives, p)
        end
    end
    if #objectives == 0 then
        for _, p in ipairs(Points.List()) do
            if Points.IsStaging(p) then
                table.insert(objectives, p)
            end
        end
    end
    if #objectives == 0 then
        clearAll(bots)
        return
    end
    local logNow = logTimer <= 0
    if logNow then
        logTimer = LOG_PERIOD
    end
    for team = 1, 2 do
        local units = {}
        for _, bot in ipairs(bots) do
            local o = bot.objective
            if o and bot.player.teamId == team then
                -- Skip bots escorting a human squad leader or locked to a valid human squad order so they don't
                -- starve team flag budgets or ping-pong with SquadLead at 1 Hz.
                if o.escort == nil and not SquadLead.HasActiveOrder(bot) then
                    local entry = Perception.Find(alive, bot.player.id)
                    -- (Crews too, so tank drivers get a director flag.)
                    local position = entry and entry.position or Vehicles.CrewPosition(bot)
                    if position then
                        table.insert(units, { bot = bot, position = position, used = false })
                    else
                        o.directorKey = nil
                    end
                end
            end
        end
        if #units > 0 then
            updateTeam(team, units, objectives, logNow)
        end
    end
end

return Director
