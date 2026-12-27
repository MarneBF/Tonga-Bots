-- Outpost: radio towers (three build tiers, 400 / 800 / 1200 health) win it; whoever builds tier 1 owns the tower.
-- Each tower has an upgrade prompt, and plant / defuse interactions for enemies / owners.
-- Every REFRESH s each team's jobs (defuse, build, upgrade, plant, then fortify) go to its nearest free bots;
-- the rest guard own towers or push enemy ones.

local Behavior = require('../Behavior')
local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Navigator = require('../Movement/Navigator')
local Steering = require('../Movement/Steering')
local Points = require('Points')
local Build = require('Build')

local Outpost = {}

local REFRESH = 1.0
local SCAN_EVERY = 15.0         -- the full walk for the towers' pieces / interactions (scanTowers)
local STATE_LOG = 20.0
local DEFENDERS = 3             -- to an armed own tower (one defender wasn't enough)
local DEFEND_SHARE = 0.4        -- of the bots without a job, guarding own towers; the rest push enemy ones
local DEFEND_RING = { 10, 25 }  -- metres from the tower
local ATTACK_RING = { 20, 35 }
local GUARD_STAY = { 20, 35 }   -- seconds at a ring spot before the next one
local GUARD_SWEEP = 1.1         -- radians either side of the outward facing a guard looks over
local BUILD_IGNORE_RANGE = 40.0 -- an enemy in view nearer than this: a builder stops to fight
local HOLD_IGNORE_RANGE = 15.0  -- ... a plant / defuse / upgrade hold
local GLANCE_EVERY = 6.0        -- a builder with nobody in view looks round this often, for GLANCE_TIME
local GLANCE_TIME = 1.0
local STALL_TIME = 20.0         -- a piece builders are on that gains nothing this long is skipped
local SKIP_TIME = 60.0
local PIECE_RANGE = 15.0        -- a tower's fortification pieces lie within this of its capture point
local PIECE_MIN_HEALTH = 300.0  -- tower tiers are 400 / 800 / 1200; the sandbags round them 50
local INTERACTION_RANGE = 12.0
local FORT_RANGE = 30.0         -- the small fortifications (sandbags, wire, crates under PIECE_MIN_HEALTH) round a tower
local FORT_JOBS = 2             -- of them built at once per own tower, FORT_BUILDERS each, after every tower job
local FORT_BUILDERS = 1
-- Supply / repair stations round an own tower come right after the tower itself (lower priority first), searched further
-- out. Stationary guns (ReconstructionType Specialized) are left out: the bot build tool can't build them.
local SUPPLY_PRIORITY = Build.SUPPLY_PRIORITY
local SUPPLY_RANGE = 60.0
local SUPPLY_JOBS = 2           -- of them built at once per own tower
local FORT_STAND_DISTANCE = 1.4 -- from a small piece's base (the build tool reaches 3 m)
local FORT_STAND_RETRY = 8.0    -- no gain from one side this long: the next side
local BUILDERS = 3
local PLANTERS = 2
local STAND_DISTANCE = 2.5      -- from a piece's base while building
local PLANT_HINT = "ID_M_PLANT_EXPLOSIVES"
local DEFUSE_HINT = "ID_M_DEFUSE_EXPLOSIVES"
local SIGHT_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

local towers = {}       -- { key, name, position, pieces = { ReconstructionEntity, ascending maxHealth }, interactions, owner }
local jobs = {}         -- player id -> job { kind, tower, piece, interaction, at }
local refreshTimer = 0.0
local scanTimer = 0.0
local stateTimer = 0.0
local surveyed = {}     -- tower key -> true (logged once)
local progress = {}     -- piece uniqueId -> { health, at (last gain), builtOn (builders first sent), skipUntil }
local plantTargets = { {}, {} } -- team -> the enemy towers its planters were sent to this refresh (the pushers follow)
local lastOwner = {}    -- tower key -> owner team (the log on a change)
local getBot = nil      -- player -> Bot or nil (Outpost.Install): only bots are given jobs
local holdOrPush        -- (defined below Move's helpers)
local noteProgress      -- (defined with buildablePiece; refreshTowers calls it)

-- botOf(player): its Bot or nil (from init.lua, as Airborne).
function Outpost.Install(botOf)
    getBot = botOf
end

function Outpost.Reset()
    towers, jobs, surveyed, lastOwner, progress, plantTargets = {}, {}, {}, {}, {}, { {}, {} }
    refreshTimer, scanTimer, stateTimer = 0.0, 0.0, 0.0
    Build.Reset()
end

function Outpost.IsHoldingInteract(bot)
    local job = bot and bot.player and jobs[bot.player.id]
    return job ~= nil and job.holdingAt ~= nil and (Clock.now - job.holdingAt) < 0.5
end

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

-- The tower spots: the mode's capture points that aren't HQ bases, away from the level origin (the prefab's unused E-G
-- sit at [0, 2, 0]).
local function towerPoints()
    local list = {}
    for _, p in ipairs(Points.List()) do
        if not Points.IsBase(p) and p.position and (p.position.x ^ 2 + p.position.z ^ 2) > 1 then
            table.insert(list, p)
        end
    end
    return list
end

local function interactionKind(interaction)
    local data = interaction.data
    if not data or not data:Is("GameInteractionEntityData") then
        return nil
    end
    local d = GameInteractionEntityData(data)
    local hint = tostring(d.FriendlyTextSid or "")
    local hold = type(d.HoldToInteractTime) == "number" and d.HoldToInteractTime or 0
    local radius = type(d.UseWithinRadius) == "number" and d.UseWithinRadius > 0.5 and d.UseWithinRadius or 3.0
    local kind = hint == PLANT_HINT and "plant" or hint == DEFUSE_HINT and "defuse" or "other"
    return kind, hold, radius, hint
end

local fortCategory = Build.Category

-- The towers' pieces and interactions, from a walk of every fortification and interaction in the level. Too slow
-- (5-8 ms) for every REFRESH: done every SCAN_EVERY s, or when a held entity is gone.
local function scanTowers()
    local points = towerPoints()
    local list = {}
    for _, p in ipairs(points) do
        table.insert(list, { key = p.key, name = p.name, position = p.position, pieces = {}, forts = {}, interactions = {}, owner = 0 })
    end
    if #list == 0 then
        return list
    end
    local iterator = EntityManager:GetIterator("ServerReconstructionEntity")
    local entity = iterator:Next()
    while entity do
        local piece = ReconstructionEntity(entity)
        local transform = piece and piece.transform
        if transform and (piece.maxHealth or 0) >= PIECE_MIN_HEALTH then
            for _, t in ipairs(list) do
                if flat(transform.trans, t.position) <= PIECE_RANGE then
                    table.insert(t.pieces, piece)
                    break
                end
            end
        elseif transform and (piece.maxHealth or 0) > 0 and piece.data and piece.data:Is("ReconstructionEntityData") then
            -- A small fortification: the nearest tower within FORT_RANGE (a supply / repair station SUPPLY_RANGE), with
            -- who may build it (TeamRestriction: 0 neutral, else the team's id - BuildTest) and what it is.
            local d = ReconstructionEntityData(piece.data)
            local category = fortCategory(d)
            if not SUPPLY_PRIORITY[category] and Build.IsWire(category, d) then
                Stats.Add("navWireBuildsSkipped")
            else
                local nearest, nearestDistance = nil, SUPPLY_PRIORITY[category] and SUPPLY_RANGE or FORT_RANGE
                for _, t in ipairs(list) do
                    local distance = flat(transform.trans, t.position)
                    if distance <= nearestDistance then
                        nearest, nearestDistance = t, distance
                    end
                end
                if nearest then
                    table.insert(nearest.forts, { entity = piece, restriction = d.TeamRestriction or 0, distance = nearestDistance,
                        category = category })
                end
            end
        end
        entity = iterator:Next()
    end
    iterator = EntityManager:GetIterator("ServerInteractionEntity")
    entity = iterator:Next()
    while entity do
        local interaction = InteractionEntity(entity)
        local transform = interaction and interaction.transform
        if transform then
            for _, t in ipairs(list) do
                if flat(transform.trans, t.position) <= INTERACTION_RANGE then
                    local kind, hold, radius, hint = interactionKind(interaction)
                    if kind then
                        table.insert(t.interactions, { entity = interaction, kind = kind, hold = hold, radius = radius, hint = hint,
                            position = transform.trans })
                    end
                    break
                end
            end
        end
        entity = iterator:Next()
    end
    for _, t in ipairs(list) do
        table.sort(t.pieces, function(a, b)
            return (a.maxHealth or 0) < (b.maxHealth or 0)
        end)
        -- (Supply / repair stations first, then nearest the tower.)
        table.sort(t.forts, function(a, b)
            local pa, pb = SUPPLY_PRIORITY[a.category] or 99, SUPPLY_PRIORITY[b.category] or 99
            if pa ~= pb then
                return pa < pb
            end
            return a.distance < b.distance
        end)
    end
    return list
end

-- Whether every piece and interaction scanTowers held is still in the world.
local function towersValid(list)
    for _, t in ipairs(list) do
        for _, piece in ipairs(t.pieces) do
            if not piece.isValid then
                return false
            end
        end
        for _, i in ipairs(t.interactions) do
            if not i.entity.isValid then
                return false
            end
        end
        for _, f in ipairs(t.forts) do
            if not f.entity.isValid then
                return false
            end
        end
    end
    return true
end

-- Each REFRESH: the held pieces' health, progress and the owner (only the towers' own entities are read).
local function refreshTowers(list)
    for _, t in ipairs(list) do
        for _, piece in ipairs(t.pieces) do
            noteProgress(piece)
        end
        -- The owner: the team of the highest standing tier. A finished tier replaces the one below (tier 1 drops to 0
        -- health), and some towers have extra low pieces that aren't the tower.
        t.owner = 0
        for k = #t.pieces, 1, -1 do
            local piece = t.pieces[k]
            if (piece.currentHealth or 0) > 0 then
                t.owner = piece.team or 0
                break
            end
        end
        if not surveyed[t.key] then
            surveyed[t.key] = true
            local parts = {}
            for _, piece in ipairs(t.pieces) do
                table.insert(parts, string.format("piece %d %.0f/%.0f %s", piece.uniqueId, piece.currentHealth or -1, piece.maxHealth or -1,
                    piece.isEnabled and "enabled" or "off"))
            end
            local hints = {}
            for _, i in ipairs(t.interactions) do
                table.insert(hints, string.format("%s '%s' hold %.1f r %.1f t1 %s t2 %s", i.kind, i.hint, i.hold, i.radius,
                    tostring(i.entity:IsEnabledForTeam(1)), tostring(i.entity:IsEnabledForTeam(2))))
            end
            local locked, teamOnly, types = 0, 0, {}
            for _, f in ipairs(t.forts) do
                locked += f.entity.isBuildLocked and 1 or 0
                teamOnly += (f.entity.buildTeam or 0) ~= 0 and 1 or 0
                local kind = f.category ~= "" and f.category or ("type " .. tostring(f.entity.reconstructionType))
                types[kind] = (types[kind] or 0) + 1
            end
            local typeParts = {}
            for kind, n in pairs(types) do
                table.insert(typeParts, kind .. ": " .. n)
            end
            for _, f in ipairs(t.forts) do
                if SUPPLY_PRIORITY[f.category] then
                    local e = f.entity
                    table.insert(typeParts, string.format("%s %d at %.0f m: %.0f/%.0f%s%s", f.category, e.uniqueId, f.distance,
                        e.currentHealth or -1, e.maxHealth or -1, e.isBuildLocked and " locked" or "", e.isEnabled and "" or " off"))
                end
            end
            Log.Info(string.format("outpost: tower %s at [%.0f, %.0f, %.0f]: %d piece(s) [%s]; %d interaction(s) [%s]; %d small fortification(s) within %.0f m (%d build-locked, %d one team's, types {%s})",
                t.name, t.position.x, t.position.y, t.position.z, #t.pieces, table.concat(parts, "; "), #t.interactions,
                table.concat(hints, "; "), #t.forts, FORT_RANGE, locked, teamOnly, table.concat(typeParts, ", ")))
        end
        if lastOwner[t.key] ~= t.owner then
            Stats.Add("outpostOwnerChanges")
            Log.Info(string.format("outpost: tower %s now %s", t.name, t.owner == 0 and "unbuilt" or ("team " .. t.owner .. "'s")))
            lastOwner[t.key] = t.owner
        end
    end
end

-- A piece builders were on that gained nothing in STALL_TIME is left alone for SKIP_TIME (it may be out of reach).
function noteProgress(piece)
    local id = piece.uniqueId
    local health = piece.currentHealth or 0
    local p = progress[id]
    if not p or health > p.health + 0.01 then
        progress[id] = { health = health, at = Clock.now, skipUntil = p and p.skipUntil or 0 }
    elseif health < p.health - 0.01 then
        p.health = health
    end
end

-- Whether `piece` (enabled, unfinished) may be given to builders now: not skipped, and - once builders were on it - it
-- gained something in STALL_TIME (else it is skipped for SKIP_TIME).
local function buildableNow(t, piece)
    local p = progress[piece.uniqueId]
    if p and Clock.now < p.skipUntil then
        return false
    end
    if p and p.builtOn and Clock.now - math.max(p.at, p.builtOn) > STALL_TIME then
        p.skipUntil, p.builtOn = Clock.now + SKIP_TIME, nil
        Stats.Add("outpostPiecesSkipped")
        Log.Limited("outpost skip", string.format("outpost: tower %s's %.0f-health piece %d gained nothing in %.0f s at %.0f - left for %.0f s (build lock %s, build team %s, type %s, team %s)",
            t.name, piece.maxHealth or 0, piece.uniqueId, STALL_TIME, piece.currentHealth or 0, SKIP_TIME, tostring(piece.isBuildLocked),
            tostring(piece.buildTeam), tostring(piece.reconstructionType), tostring(piece.team)))
        return false
    end
    return true
end

local toolCanBuild = Build.ToolCanBuild

-- The tower's first piece this team can build now: enabled, unfinished, not skipped, and the tower unbuilt or its own.
local function buildablePiece(t, team)
    if t.owner ~= 0 and t.owner ~= team then
        return nil
    end
    for _, piece in ipairs(t.pieces) do
        -- (Generic pieces only: the build tool can't build the others, e.g. stationary guns.)
        if piece.isEnabled and not piece.isConstructed and (piece.reconstructionType or 0) == 0 and toolCanBuild(piece, team)
            and buildableNow(t, piece) then
            return piece
        end
    end
    return nil
end

-- Small fortifications round an own tower the team may build (enabled, unfinished, not the other team's, toolCanBuild).
-- Returns two lists: up to SUPPLY_JOBS supply / repair stations, and up to FORT_JOBS of the rest.
local function fortPieces(t, team)
    local supply, other = {}, {}
    if t.owner ~= team then
        return supply, other
    end
    for _, f in ipairs(t.forts) do
        local piece = f.entity
        local isSupply = SUPPLY_PRIORITY[f.category] ~= nil
        local list = isSupply and supply or other
        -- (No window boards or ladders: they sit too high up a wall for the 3 m build tool to reach.)
        if f.category ~= "StatsUnlockWindow" and f.category ~= "StatsUnlockLadder" and #list < (isSupply and SUPPLY_JOBS or FORT_JOBS) and (f.restriction == 0 or f.restriction == team)
            and piece.isEnabled and not piece.isConstructed and (piece.reconstructionType or 0) == 0
            and not ((piece.currentHealth or 0) > 0 and (piece.team or 0) ~= 0 and piece.team ~= team) and toolCanBuild(piece, team) then
            noteProgress(piece)
            if buildableNow(t, piece) then
                table.insert(list, piece)
            end
        end
        if #supply >= SUPPLY_JOBS and #other >= FORT_JOBS then
            break
        end
    end
    return supply, other
end

local function usableInteraction(t, kind, team)
    for _, i in ipairs(t.interactions) do
        if i.kind == kind and i.entity.isValid and i.entity:IsEnabledForTeam(team) then
            return i
        end
    end
    return nil
end

-- The team's jobs, by priority.
local function jobsFor(team)
    local profile = Behavior.For(team)
    local list = {}
    for _, t in ipairs(towers) do
        if t.owner == team then
            local defuse = usableInteraction(t, "defuse", team)
            if defuse then
                table.insert(list, { kind = "defuse", tower = t, interaction = defuse, at = defuse.position, slots = DEFENDERS + math.round(profile.defense * 2), priority = 1 })
            end
        end
        local piece = buildablePiece(t, team)
        if piece then
            table.insert(list, { kind = "build", tower = t, piece = piece, at = piece.transform.trans, slots = BUILDERS + math.round(profile.engineer * 2), priority = 2 })
        end
        -- (Only while the top tier is still locked: the upgrade prompt stays usable after tier 3 stands.)
        local top = t.pieces[#t.pieces]
        local topLocked = top ~= nil and not top.isEnabled and not top.isConstructed
        if t.owner == team and topLocked then
            -- The upgrade: the "other" prompt only the owner can use (a neutral one usable by both isn't it).
            for _, i in ipairs(t.interactions) do
                if i.kind == "other" and i.entity.isValid and i.entity:IsEnabledForTeam(team) and not i.entity:IsEnabledForTeam(3 - team) then
                    table.insert(list, { kind = "upgrade", tower = t, interaction = i, at = i.position, slots = 1, priority = 3 })
                    break
                end
            end
        end
        if t.owner ~= 0 and t.owner ~= team then
            local plant = usableInteraction(t, "plant", team)
            if plant then
                table.insert(list, { kind = "plant", tower = t, interaction = plant, at = plant.position, slots = PLANTERS, priority = 4 })
            end
        end
        -- (Supply / repair stations right after the tower's own build job; other fortifications after everything.)
        local supply, other = fortPieces(t, team)
        if #supply > 0 then
            Log.Limited("outpost supply job", string.format("outpost: team %d - %d supply / repair station(s) to build at tower %s", team,
                #supply, t.name))
        end
        for _, piece in ipairs(supply) do
            table.insert(list, { kind = "build", fort = true, supply = true, tower = t, piece = piece, at = piece.transform.trans,
                slots = FORT_BUILDERS, priority = 2.5 })
        end
        for _, piece in ipairs(other) do
            table.insert(list, { kind = "build", fort = true, tower = t, piece = piece, at = piece.transform.trans, slots = FORT_BUILDERS,
                priority = 5 })
        end
    end
    table.sort(list, function(a, b)
        return a.priority < b.priority
    end)
    return list
end

local function pieceId(job)
    return job and job.piece and job.piece.isValid and job.piece.uniqueId or nil
end

local function sameJob(old, job)
    if not old or old.kind ~= job.kind or old.tower.key ~= job.tower.key then
        return false
    end
    if job.kind == "build" then
        local oid, nid = pieceId(old), pieceId(job)
        return oid ~= nil and oid == nid
    end
    return true
end

local function clearOrphanBuiltOn(activeJobs, aliveSet)
    local assignedIds = {}
    for playerId, job in pairs(activeJobs) do
        if not aliveSet or aliveSet[playerId] then
            local id = pieceId(job)
            if id then
                assignedIds[id] = true
            end
        end
    end
    for id, p in pairs(progress) do
        if p.builtOn and not assignedIds[id] then
            p.builtOn = nil
        end
    end
end

local function assign(alive)
    local previous = jobs
    jobs = {}
    plantTargets = { {}, {} }
    local aliveSet = {}
    for _, entry in ipairs(alive) do
        aliveSet[entry.id] = true
    end
    clearOrphanBuiltOn(previous, aliveSet)
    for team = 1, 2 do
        local free = {}
        for _, entry in ipairs(alive) do
            -- (Not a gunner on a post: Perception lists them as on foot now, but they're seated.)
            if entry.team == team and not entry.onGunPost and (not getBot or getBot(entry.player)) then
                table.insert(free, entry)
            end
        end
        for _, job in ipairs(jobsFor(team)) do
            if job.kind == "plant" then
                table.insert(plantTargets[team], job.tower)
            end
            -- (The bots already on it first - a job doesn't hop between bots each refresh - then the nearest.)
            table.sort(free, function(a, b)
                local sa = sameJob(previous[a.id], job) and -1e6 or 0
                local sb = sameJob(previous[b.id], job) and -1e6 or 0
                return sa + flat(a.position, job.at) < sb + flat(b.position, job.at)
            end)
            for _ = 1, math.min(job.slots, #free) do
                local entry = table.remove(free, 1)
                local old = previous[entry.id]
                -- (The same job as last refresh keeps its timers, or the glance and hold release would never come.)
                local same = sameJob(old, job)
                local samePiece = same and job.kind == "build"
                jobs[entry.id] = { kind = job.kind, fort = job.fort, supply = job.supply, tower = job.tower, piece = job.piece, interaction = job.interaction, at = job.at,
                    stand = samePiece and old.stand or nil,
                    standFail = samePiece and old.standFail or nil,
                    glanceAt = samePiece and old.glanceAt or nil,
                    gainAt = samePiece and old.gainAt or nil,
                    lastHealth = samePiece and old.lastHealth or nil,
                    sides = samePiece and old.sides or nil,
                    holdStart = same and old.holdStart or nil,
                    holdingAt = same and old.holdingAt or nil,
                    probed = samePiece and old.probed or nil }
                if not same then
                    local kind = job.supply and "supply" or job.fort and "fortify" or job.kind
                    Stats.Add("outpostJobs_" .. kind)
                    Log.Limited("outpost job", string.format("outpost: %s (team %d) -> %s at tower %s, %.0f m away", tostring(entry.player.name),
                        team, kind, job.tower.name, flat(entry.position, job.at)))
                end
            end
        end
    end
    clearOrphanBuiltOn(jobs, nil)
end

-- Once a simulation tick (Outpost only).
function Outpost.Update(deltaTime, alive)
    refreshTimer -= deltaTime
    if refreshTimer > 0 then
        return
    end
    refreshTimer = REFRESH
    scanTimer -= REFRESH
    if scanTimer <= 0 or #towers == 0 or not towersValid(towers) then
        scanTimer = SCAN_EVERY
        towers = scanTowers()
        Stats.Add("outpostScans")
    end
    refreshTowers(towers)
    assign(alive)
    -- Every STATE_LOG s: each tower's tiers and which of its interactions each team can use (the upgrade and plant
    -- prompts can only be read here, live).
    stateTimer -= REFRESH
    if stateTimer <= 0 then
        stateTimer = STATE_LOG
        for _, t in ipairs(towers) do
            local parts = {}
            for _, piece in ipairs(t.pieces) do
                table.insert(parts, string.format("%.0f/%.0f%s", piece.currentHealth or -1, piece.maxHealth or -1,
                    piece.isEnabled and "" or " off"))
            end
            local usable = {}
            for _, i in ipairs(t.interactions) do
                table.insert(usable, string.format("%s t1 %s t2 %s", i.kind, i.entity:IsEnabledForTeam(1) and "Y" or "n",
                    i.entity:IsEnabledForTeam(2) and "Y" or "n"))
            end
            Log.Info(string.format("outpost state: tower %s owner %d - tiers [%s] - %s", t.name, t.owner, table.concat(parts, ", "),
                table.concat(usable, "; ")))
        end
    end
end

-- A navmesh spot `distance` (STAND_DISTANCE) from the piece's base, on the bot's side first (`turn` rad round from it),
-- with a clear line from the eye to it.
local function standSpot(base, feet, distance, turn)
    return Build.StandSpot(base, feet, distance or STAND_DISTANCE, turn)
end

-- A hold-to-use interaction: walk within reach, face it, hold interact (`hold` s, a tap for 0), then let go a second.
local function useInteraction(bot, transform, job, deltaTime)
    local i = job.interaction
    local feet = transform.trans
    local reach = math.max(0.25, math.min(i.radius - 0.75, 3.0))
    local d = flat(feet, i.position)
    if d > reach then
        bot.objective.activity = string.format("to the %s at tower %s (%.0f m)", job.kind, job.tower.name, d)
        Navigator.NavigateTo(bot, transform, i.position, deltaTime, d > 15)
        job.holdStart = nil
        job.holdingAt = nil
        return true
    end
    Steering.Face(bot, transform, i.position.x - feet.x, i.position.z - feet.z, deltaTime)
    job.holdStart = job.holdStart or Clock.now
    local held = Clock.now - job.holdStart
    local need = math.max(i.hold, 0.3) + 0.5
    if held < need then
        bot.action.interact = true
        job.holdingAt = Clock.now
        Stats.Add("outpostInteractTicks")
    elseif held > need + 1.0 then
        job.holdStart = nil -- (again, if the job is still there)
        job.holdingAt = nil
        Log.Limited("outpost use", string.format("outpost: %s held the %s at tower %s for %.1f s (hint %s)", bot.name, job.kind,
            job.tower.name, need, i.hint))
    else
        job.holdingAt = nil
    end
    bot.objective.activity = string.format("%s at tower %s (%.1f s held)", job.kind, job.tower.name, held)
    return true
end

-- A spot round tower `t`, radiusMin-radiusMax m out on the bot's own bearing (a golden-angle step per player id, so a
-- team spreads round it), on the navmesh, with a clear line to the tower; else the next of 8 bearings; else nil.
local function ringSpot(bot, t, radiusMin, radiusMax, step)
    local id = bot.player.id + (step or 0) * 3
    local radius = radiusMin + (id * 7.3) % (radiusMax - radiusMin)
    local base = id * 2.39996
    local target = t.position + vector.create(0, 2.0, 0)
    for k = 0, 7 do
        local bearing = base + k * 0.785
        local p = vector.create(t.position.x + math.cos(bearing) * radius, t.position.y, t.position.z + math.sin(bearing) * radius)
        local snapped = NavMesh:Snap(p)
        if snapped and math.abs(snapped.y - t.position.y) < 8 and flat(snapped, p) < 3
            and not Game:IsOutsideCombatArea(snapped, bot.player.teamId)
            and RaycastManager:Raycast(snapped + vector.create(0, 1.6, 0), target, SIGHT_FLAGS, 0.9) == nil then
            return snapped
        end
    end
    return nil
end

-- No job: DEFEND_SHARE of the team guard own towers from spots on a ring (facing out); the rest push an enemy tower
-- (clearing the way for planters), else an unbuilt one, else guard.
-- Returns the tower, mode ("guard" / "push") and ring radii, or nil with no tower.
local function holdTower(bot)
    local team = bot.player.teamId
    local own, enemy, unbuilt = {}, {}, {}
    for _, t in ipairs(towers) do
        table.insert(t.owner == team and own or t.owner == 0 and unbuilt or enemy, t)
    end
    local defender = (bot.player.id * 0.6180339) % 1 < DEFEND_SHARE + Behavior.For(bot.player.teamId).guardDelta
    -- Push where the team's planters go: alone they die short of the tower.
    local planted = plantTargets[team]
    if planted and #planted > 0 then
        enemy = planted
    end
    local pool, mode, radiusMin, radiusMax
    if defender and #own > 0 then
        pool, mode, radiusMin, radiusMax = own, "guard", DEFEND_RING[1], DEFEND_RING[2]
    elseif #enemy > 0 then
        pool, mode, radiusMin, radiusMax = enemy, "push", ATTACK_RING[1], ATTACK_RING[2]
    elseif #unbuilt > 0 then
        pool, mode, radiusMin, radiusMax = unbuilt, "push", DEFEND_RING[1], DEFEND_RING[2]
    elseif #own > 0 then
        pool, mode, radiusMin, radiusMax = own, "guard", DEFEND_RING[1], DEFEND_RING[2]
    else
        return nil
    end
    return pool[bot.player.id % #pool + 1], mode, radiusMin, radiusMax
end

function holdOrPush(bot, transform, deltaTime)
    local o = bot.objective
    local team = bot.player.teamId
    local t, mode, radiusMin, radiusMax = holdTower(bot)
    if not t then
        return false
    end
    local hold = bot.outpostHold
    if not hold or hold.key ~= t.key or hold.mode ~= mode then
        hold = { key = t.key, mode = mode, step = 0, spot = ringSpot(bot, t, radiusMin, radiusMax) or t.position }
        bot.outpostHold = hold
        Stats.Add(mode == "guard" and "outpostGuards" or "outpostPushes")
    end
    o.why = string.format("%s tower %s (%s)", mode, t.name, t.owner == team and "ours" or t.owner == 0 and "unbuilt" or "enemy")
    local feet = transform.trans
    local d = flat(feet, hold.spot)
    o.activity = string.format("%.0f m from its spot", d)
    if d > 3 then
        hold.arrived = nil
        Navigator.NavigateTo(bot, transform, hold.spot, deltaTime, d > 30)
        return true
    end
    -- At the spot: GUARD_STAY s, then the next spot round the ring.
    hold.arrived = hold.arrived or (Clock.now + GUARD_STAY[1] + math.random() * (GUARD_STAY[2] - GUARD_STAY[1]))
    if Clock.now >= hold.arrived then
        hold.step += 1
        hold.spot = ringSpot(bot, t, radiusMin, radiusMax, hold.step) or hold.spot
        hold.arrived = nil
        Stats.Add("outpostRingMoves")
    end
    -- Sweeping the outside: GUARD_SWEEP rad either side of facing away from the tower (where an attacker comes from), a
    -- sweep every ~12 s; a pusher the same round the direction of the tower.
    local outX, outZ = feet.x - t.position.x, feet.z - t.position.z
    if mode ~= "guard" then
        outX, outZ = -outX, -outZ
    end
    local angle = math.atan2(outZ, outX) + math.sin(Clock.now * 0.5 + bot.player.id) * GUARD_SWEEP
    Steering.Face(bot, transform, math.cos(angle), math.sin(angle), deltaTime)
    return true
end

-- Nothing to fight: the bot's Outpost job. False when it has none (the caller holds at a tower).
function Outpost.Move(bot, transform, deltaTime)
    local job = jobs[bot.player.id]
    local o = bot.objective
    local soldier = bot:Soldier()
    if not job or not soldier then
        Build.Stop(bot)
        return holdOrPush(bot, transform, deltaTime)
    end
    o.why = string.format("%s at tower %s", job.kind, job.tower.name)
    if job.kind ~= "build" then
        Build.Stop(bot)
        return useInteraction(bot, transform, job, deltaTime)
    end
    local piece = job.piece
    local base = piece.isValid and piece.transform and piece.transform.trans
    if not base then
        jobs[bot.player.id] = nil
        Build.Stop(bot)
        return false
    end
    local feet = transform.trans
    local standDistance = job.fort and FORT_STAND_DISTANCE or STAND_DISTANCE
    -- A small piece that gained nothing in FORT_STAND_RETRY s from here: try the next side (the tool's ray is only 3 m).
    if job.fort and job.stand and job.gainAt and Clock.now - job.gainAt > FORT_STAND_RETRY then
        job.sides = (job.sides or 0) + 1
        job.stand = standSpot(base, feet, standDistance, job.sides * 2.1) or job.stand
        job.gainAt = Clock.now
        Stats.Add("outpostFortSideMoves")
    end
    local standStatus = "ok"
    if not job.stand then
        local spot, status = Build.ResolveStandSpot(job, piece.uniqueId or piece, base, feet, standDistance, soldier)
        standStatus = spot and "ok" or status
    end
    if not job.stand and standStatus == "deferred" then
        o.activity = string.format("waiting to build tower %s", job.tower.name)
        return true
    end
    -- A small piece with no stand spot (none on the navmesh within 2 m of its height with a clear view): out of reach -
    -- skipped now, not after STALL_TIME of building at nothing.
    if job.fort and not job.stand and standStatus == "blocked" then
        local p = progress[piece.uniqueId]
        if p then
            p.skipUntil, p.builtOn = Clock.now + SKIP_TIME, nil
        end
        Stats.Add("outpostNoStandSkips")
        Log.Limited("outpost no stand", string.format("outpost: piece %d at tower %s has no stand spot within reach - skipped for %.0f s",
            piece.uniqueId, job.tower.name, SKIP_TIME))
        jobs[bot.player.id] = nil
        Build.Stop(bot)
        return false
    end
    local stand = job.stand or base
    local d = flat(feet, stand)
    -- A small piece needs a clear eye line too (the build tool drops blocked hits). Not a tower tier: its own body
    -- stands between the eye and its base.
    local fromBase = flat(feet, base)
    local near = (job.fort and Build.InReach(feet, base, fromBase))
        or (not job.fort and fromBase <= standDistance + 1.0) -- (Fortify's rule for small pieces)
    local clear = true
    if job.fort and near then
        if not job.lineAt or Clock.now - job.lineAt > 0.5 then
            job.lineAt, job.lineClear = Clock.now, Build.EyeLineClear(feet, base)
            if not job.lineClear and d <= 0.6 then
                job.sides = (job.sides or 0) + 1
                job.stand = standSpot(base, feet, standDistance, job.sides * 2.1) or job.stand
                stand = job.stand or base
                d = flat(feet, stand)
                Stats.Add("outpostBlockedSideMoves")
            end
        end
        clear = job.lineClear
    end
    if d > (job.fort and 0.6 or 1.2) and not (near and clear) then
        o.activity = string.format("to build tower %s (%.0f m)", job.tower.name, d)
        Navigator.NavigateTo(bot, transform, stand, deltaTime, d > 15)
        return true
    end
    -- A look round every GLANCE_EVERY s (the fire key let go): facing the piece, a builder never noticed who came up
    -- behind it.
    job.glanceAt = job.glanceAt or (Clock.now + GLANCE_EVERY)
    if Clock.now >= job.glanceAt then
        if Clock.now < job.glanceAt + GLANCE_TIME then
            Steering.LookAround(bot, transform, 3.0, deltaTime)
            o.activity = string.format("building tower %s - looking round", job.tower.name)
            Stats.Add("outpostBuildGlanceTicks")
            return true
        end
        job.glanceAt = Clock.now + GLANCE_EVERY
    end
    local state = Build.Step(bot, soldier, transform, piece, deltaTime)
    -- (The stall clock runs from the first bot actually building, not from the job: the walk there can take longer.)
    local p = progress[piece.uniqueId]
    if p and state == "building" and not p.builtOn then
        p.builtOn = Clock.now
    end
    -- (The side-move clock: from the tool being out, reset by every gain.)
    if state == "building" then
        local health = piece.currentHealth or 0
        if not job.gainAt or health > (job.lastHealth or 0) + 0.01 then
            job.gainAt = Clock.now
        end
        job.lastHealth = health
        -- A small piece built on 5 s with no gain: where the bot stands, its aim and what the eye line meets. Once per job.
        if job.fort and job.gainAt and Clock.now - job.gainAt > 5 and not job.probed then
            job.probed = true
            local eye = feet + vector.create(0, 1.6, 0)
            local to = base + vector.create(0, 0.6, 0)
            local hits = RaycastManager:CollisionRaycast(eye, to, 5, MaterialFlags.MfSeeThrough, SIGHT_FLAGS)
            local list = {}
            for _, hit in ipairs(hits) do
                local at = eye + (to - eye) * (hit.fraction or 0)
                table.insert(list, string.format("%.2f m from the eye, %.2f m from the base (flags 0x%x)", (hit.fraction or 0) *
                    math.sqrt((to.x - eye.x) ^ 2 + (to.y - eye.y) ^ 2 + (to.z - eye.z) ^ 2), flat(at, base), hit.material or 0))
            end
            local data = piece.data and piece.data:Is("ReconstructionEntityData") and ReconstructionEntityData(piece.data)
            Stats.Add("outpostStallProbes")
            Log.Limited("outpost probe", string.format("outpost: %s no gain 5 s on %s piece %d at tower %s, %.0f/%.0f, %.1f m from its base (%.1f m below the eye), eye line %s, %s; %d hit(s) [%s]",
                bot.name, data and fortCategory(data) or "?", piece.uniqueId, job.tower.name, health, piece.maxHealth or 0, flat(feet, base),
                feet.y + 1.6 - base.y, Build.EyeLineClear(feet, base) and "clear" or "BLOCKED", Build.Describe(bot), #hits, table.concat(list, ", ")))
        end
    end
    o.activity = string.format("building tower %s: %.0f / %.0f (%s, %s)", job.tower.name, piece.currentHealth or 0, piece.maxHealth or 0,
        state, Build.Describe(bot))
    if state == "done" then
        Stats.Add(job.supply and "outpostSupplyFinished" or job.fort and "outpostFortsFinished" or "outpostPiecesFinished")
        Log.Limited(job.supply and "outpost supply built" or job.fort and "outpost fort built" or "outpost built",
            string.format("outpost: %s finished a %.0f-health %s tower %s", bot.name, piece.maxHealth or 0,
            job.supply and "supply / repair station by" or job.fort and "fortification round" or "piece of", job.tower.name))
    end
    if state == "done" or state == "gone" then
        jobs[bot.player.id] = nil
        return false
    end
    return true
end

-- A bot at its job (within 4 m) keeps at it only while the enemy in view is beyond BUILD_IGNORE_RANGE /
-- HOLD_IGNORE_RANGE and nobody hit it recently (combat.attackerTimer); else it fights.
function Outpost.Commit(bot, transform, enemy)
    local job = jobs[bot.player.id]
    if not job then
        return false
    end
    local feet = transform.trans
    local at = job.kind == "build" and (job.stand or job.at) or job.at
    if flat(feet, at) > 4.0 or (bot.combat.attackerTimer or 0) > 0 then
        return false
    end
    if enemy and flat(feet, enemy.position) < (job.kind == "build" and BUILD_IGNORE_RANGE or HOLD_IGNORE_RANGE) then
        Stats.Add("outpostJobFightBreaks")
        return false
    end
    return true
end

-- Where the bot's Outpost task points: its job, else the tower it guards or pushes (Targeting's hint, and a vehicle
-- driver's goal via Bot:OrderGoal, so drivers without a job don't sit parked).
function Outpost.Hint(bot)
    local job = jobs[bot.player.id]
    if job then
        return job.at
    end
    local t, mode = holdTower(bot)
    if not t then
        return nil
    end
    local hold = bot.outpostHold
    if hold and hold.key == t.key and hold.mode == mode then
        return hold.spot
    end
    return t.position
end

return Outpost
