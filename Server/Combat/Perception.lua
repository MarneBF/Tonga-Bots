-- What a bot can perceive: a per-tick snapshot of every living soldier, eye and chest heights by the game's own pose,
-- and the rays for sight and for the line of fire. Soldiers in a vehicle are left out of the list.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Vehicles = require('../Vehicles')

local Perception = {}
local capsuleSample = 0 -- (the fireCapsule stat sample count)
local EXPOSED_POS_MAX_DRIFT = 3.0 -- m max drift between soldier transform and emplacement origin
local exposedPostCache = {} -- controllableType -> boolean

local function isExposedEmplacement(controllableType)
    if not controllableType then
        return false
    end
    local cached = exposedPostCache[controllableType]
    if cached ~= nil then
        return cached
    end
    local lower = controllableType:lower()
    local res = lower:find("/veh_stationary_", 1, true) ~= nil or lower:find("/veh_towable_", 1, true) ~= nil
    exposedPostCache[controllableType] = res
    return res
end

local function flatDistSq(a, b)
    local dx = a.x - b.x
    local dz = a.z - b.z
    return dx * dx + dz * dz
end

-- Enemies a team's bots have in sight (the game's spotting marks them for the whole team): enemy id -> { team, position,
-- at }. A defender watches the nearest one instead of the attackers' HQ (Conquest's threat).
local spotted = {}
local hotspots = {}

function Perception.NoteSpotted(team, soldier)
    spotted[soldier.id] = { team = team, position = soldier.position, at = Clock.now,
        fwdX = soldier.fwdX or 0, fwdZ = soldier.fwdZ or 0 }
end

-- Recent team sightings only. One record per enemy, regardless of how many bots saw it.
-- Bound the influence of a crowd, and remember its facing for a possible rear approach.
function Perception.Contact(team, at)
    local count, x, z = 0, 0, 0
    for id, s in pairs(spotted) do
        local age = Clock.now - s.at
        if age > 30 then
            spotted[id] = nil
        elseif s.team == team and age <= 12 and flatDistSq(at, s.position) <= 55 * 55 then
            local weight = age <= 6 and 1 or 0.5
            count += weight
            x += s.fwdX * weight
            z += s.fwdZ * weight
        end
    end
    local length = math.sqrt(x * x + z * z)
    if length > 0.3 * count then
        return count / (count + 2), x / length, z / length
    end
    return count / (count + 2)
end

-- Cache the densest group for two seconds per team. A lone sighting is not a battle.
function Perception.Hotspot(team)
    local cached = hotspots[team]
    if cached and Clock.now < cached.untilTime then
        return cached.position
    end
    local best, score = nil, 0.49
    for _, s in pairs(spotted) do
        if s.team == team and Clock.now - s.at <= 6 then
            local heat = Perception.Contact(team, s.position)
            if heat > score then
                best, score = s.position, heat
            end
        end
    end
    hotspots[team] = { position = best, untilTime = Clock.now + 2 }
    return best
end

-- The nearest enemy `team`'s bots saw in the last `maxAge` s within `maxDistance` m of `near`, or nil.
function Perception.NearestSpotted(team, near, maxAge, maxDistance)
    local best, bestD = nil, maxDistance
    for id, s in pairs(spotted) do
        if Clock.now - s.at > 30 then
            spotted[id] = nil
        elseif s.team == team and Clock.now - s.at <= maxAge then
            local d = math.sqrt((s.position.x - near.x) ^ 2 + (s.position.z - near.z) ^ 2)
            if d < bestD then
                best, bestD = s.position, d
            end
        end
    end
    return best
end

local POSE_CROUCH = CharacterPoseType.CharacterPoseType_Crouch
local POSE_PRONE = CharacterPoseType.CharacterPoseType_Prone

-- Sight: no water, ragdolls, characters or phantoms, with detail collision (doors, fences and thin props only have that).
local SIGHT_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)
-- Line of fire: the sight flags with characters.
local FIRE_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckPhantoms)

-- Material flags: valid bit 0x800, flag bits 0xFFF (penetrable 0x1, see-through 0x8 for glass and nets).
local MATERIAL_VALID = 0x800
local MATERIAL_FLAG_BITS = 0xFFF
local SIGHT_END_FRACTION = 0.03 -- ignore hits in the last 3% of short sight rays ...
local SIGHT_END_MAX_METRES = 0.45 -- m ... capped so mid/long-range bushes near the target still block sight

-- Eye height above the feet by pose, from the game's DefaultSoldierPhysics data: stand 1.6, crouch 1.0, prone 0.3.
function Perception.EyeHeight(pose)
    return pose == POSE_PRONE and 0.3 or pose == POSE_CROUCH and 1.0 or 1.6
end

-- The chest (aim and sight point): 0.3 m under the eye standing or crouched, 0.25 m off the ground prone.
function Perception.ChestHeight(pose)
    return pose == POSE_PRONE and 0.25 or pose == POSE_CROUCH and 0.7 or 1.3
end

function Perception.IsProne(pose)
    return pose == POSE_PRONE
end

-- Health as a fraction 0..1 (1 when unread). Max defaults to 100 when not above 1 (soldiers' max reads -280).
function Perception.HealthFraction(health, maxHealth)
    if health == nil or health ~= health then
        return 1.0
    end
    if health <= 0 then
        return 0.0
    end
    return math.clamp(health / ((maxHealth and maxHealth > 1) and maxHealth or 100), 0, 1)
end

-- The TEST SUMMARY's range columns: <15, 15-40, 40-80, >80 m.
function Perception.RangeBucket(metres)
    return metres < 15 and "Under15" or metres < 40 and "15to40" or metres < 80 and "40to80" or "Over80"
end

-- Gunfire, by the game's own ammo count, per player id: { loaded, slot, lastShot, seenAt }.
local shotStates = {}
local hurtAt = {} -- player id -> Clock.now of its last damage taken (Perception.NoteHurt, from Combat's damage hook)
local lastPruneAt = 0.0

-- How long after firing or being hit a soldier counts as in combat (no squad spawn on a squadmate in combat).
local IN_COMBAT_TIME = 5.0

function Perception.NoteHurt(playerId)
    hurtAt[playerId] = Clock.now
end

-- Whether the player fired or was hit in the last IN_COMBAT_TIME s.
function Perception.InCombat(playerId)
    local shot = shotStates[playerId]
    return (shot ~= nil and Clock.now - shot.lastShot < IN_COMBAT_TIME)
        or (hurtAt[playerId] ~= nil and Clock.now - hurtAt[playerId] < IN_COMBAT_TIME)
end

-- Every living soldier this tick: { player, id, team, soldier, position (feet), pose, fwdX, fwdZ, firing, manDown }.
-- firing: the same gun's loaded rounds dropped in the last 0.5 s (a weapon switch isn't a shot).
-- Man-down soldiers are in Perception.Downed() instead. One snapshot call for all soldiers (per-property reads were slow).
local downedList = {}

-- Each soldier's last snapshot entry by player id: where it was when Player:Killed comes. Cleared on a new level.
local lastEntry = {}

-- Live smoke clouds this snapshot (the game's own concealment cylinders); sight asks about smoke only while any are up.
-- (Must be declared before ResetLast / Snapshot, or they write a global.)
local smokeUp = false
local smokeVolumes = {} -- (SmokeManager:GetVolumes of the last snapshot: position, radius, top)

-- The soldiers on foot of the last snapshot (what Snapshot returned; BotSpawner's flag pick reads it between ticks).
local aliveList = {}

function Perception.Last(id)
    return lastEntry[id]
end

function Perception.ResetLast()
    lastEntry = {}
    exposedPostCache = {}
    spotted = {}
    hotspots = {}
    shotStates = {}
    hurtAt = {}
    lastPruneAt = 0.0
    aliveList = {}
    downedList = {}
    smokeUp = false
    smokeVolumes = {}
end

function Perception.Alive()
    return aliveList
end

-- The man-down soldiers of the last snapshot (same entry fields, manDown true).
function Perception.Downed()
    return downedList
end

function Perception.Snapshot()
    -- Man-down soldiers go to Perception.Downed (revives), not to the alive list.
    local all = PlayerManager:GetSoldierSnapshot()
    local volumes = SmokeManager:GetVolumes()
    if (#volumes > 0) ~= smokeUp then
        Log.Limited("smoke", string.format("smoke: %d live cloud(s)%s", #volumes, #volumes > 0 and string.format(
            " - first at [%.1f, %.1f, %.1f], radius %.1f m, top %.1f, type %d", volumes[1].position.x, volumes[1].position.y,
            volumes[1].position.z, volumes[1].radius, volumes[1].top, volumes[1].type) or ""))
    end
    smokeUp = #volumes > 0
    smokeVolumes = volumes
    -- Map players currently manning open stationary/towable emplacements so bots can engage them directly.
    -- Enclosed vehicles (tanks, planes, transports) stay excluded because their soldiers are armored or offset.
    local gunPostByPlayer = nil
    if Vehicles and Vehicles.List then
        for _, v in ipairs(Vehicles.List()) do
            if v.crewTeam ~= 0 and isExposedEmplacement(v.type) and v.entity and v.entity.isValid then
                local gunner = v.entity:GetPlayerInEntry(0)
                if gunner and gunner.id then
                    gunPostByPlayer = gunPostByPlayer or {}
                    gunPostByPlayer[gunner.id] = v
                end
            end
        end
    end
    local alive, downed = {}, {}
    local driftSq = EXPOSED_POS_MAX_DRIFT * EXPOSED_POS_MAX_DRIFT
    for _, entry in ipairs(all) do
        if not entry.inVehicle then
            table.insert(entry.manDown and downed or alive, entry)
        elseif not entry.manDown and gunPostByPlayer and gunPostByPlayer[entry.id] then
            local post = gunPostByPlayer[entry.id]
            local safePos = post.position
            if entry.position and flatDistSq(entry.position, post.position) <= driftSq then
                safePos = entry.position
            elseif entry.player and entry.player.seatTransform and entry.player.seatTransform.trans
                and flatDistSq(entry.player.seatTransform.trans, post.position) <= driftSq then
                safePos = entry.player.seatTransform.trans
            end
            -- (The snapshot's entries are new each call, so change it in place: keeps health / maxHealth / slot.)
            entry.position = safePos
            entry.inVehicle = false
            entry.onGunPost = true
            table.insert(alive, entry)
        end
        lastEntry[entry.id] = entry
    end
    downedList = downed
    aliveList = alive
    local now = Clock.now
    for _, entry in ipairs(alive) do
        local loaded = entry.loaded
        local state = shotStates[entry.id]
        if loaded then
            if not state then
                state = { loaded = -1, firing = nil, lastShot = -1e9, seenAt = now }
                shotStates[entry.id] = state
            end
            -- The same gun (its WeaponFiring) - a switch or a respawn isn't a shot.
            local firing = entry.firingId
            if state.loaded >= 0 and loaded < state.loaded then
                if firing ~= nil and firing == state.firing then
                    state.lastShot = now
                else
                    Stats.Add("heardSwitchesIgnored")
                end
            end
            state.loaded, state.firing, state.seenAt = loaded, firing, now
        elseif state then
            state.seenAt = now
        end
        entry.firing = state ~= nil and now - state.lastShot < 0.5
    end
    if now - lastPruneAt > 60.0 then
        lastPruneAt = now
        for id, state in pairs(shotStates) do
            if now - (state.seenAt or 0) > 60.0 then
                shotStates[id] = nil
            end
        end
        for id, at in pairs(hurtAt) do
            if now - at > 60.0 then
                hurtAt[id] = nil
            end
        end
    end
    return alive
end

-- Each list's id -> entry index, built on its first lookup (weak keys drop it with the list); linear search was too slow.
local indexes = setmetatable({}, { __mode = "k" })

-- The snapshot entry of player id in `alive` (any list of snapshot entries), or nil.
function Perception.Find(alive, id)
    if id == nil then
        return nil
    end
    local index = indexes[alive]
    if not index then
        index = {}
        for _, entry in ipairs(alive) do
            index[entry.id] = entry
        end
        indexes[alive] = index
    end
    return index[id]
end

local function materialPasses(material, mask)
    return bit32.band(material, MATERIAL_VALID) ~= 0 and bit32.band(material, MATERIAL_FLAG_BITS, mask) ~= 0
end

-- A live smoke cloud hides the line (BFV's AI rules: a line that ends inside the cloud, or crosses it).
local function smokeBlocks(from, to)
    if not smokeUp then
        return false
    end
    Stats.Add("sightSmokeChecks")
    local blocked = SmokeManager:IsSightBlocked(from, to)
    -- The eye inside a cloud and the target more than 4 m out: blocked too (the game's rule lets a line see out of it).
    if not blocked and (to.x - from.x) ^ 2 + (to.z - from.z) ^ 2 >= 16 then
        for _, v in ipairs(smokeVolumes) do
            local p = v.position
            if (from.x - p.x) ^ 2 + (from.z - p.z) ^ 2 <= v.radius * v.radius and from.y >= p.y and from.y <= v.top then
                blocked = true
                Stats.Add("sightEyeInSmoke")
                break
            end
        end
    end
    if blocked then
        Stats.Add("sightSmoke")
    end
    Log.Limited("smoke check", string.format("smoke check [%.1f, %.1f, %.1f] -> [%.1f, %.1f, %.1f]: %s", from.x, from.y, from.z,
        to.x, to.y, to.z, blocked and "HIDDEN by smoke" or "clear"))
    return blocked
end

-- A live smoke cloud on the line from -> to.
function Perception.IsSmokeBetween(from, to)
    return smokeBlocks(from, to)
end

-- Sight (a bot looking): blocked when the first hit the game doesn't mark see-through lies before the end (the last
-- 3%, capped at 0.45 m, is the target's own cover edge), or by smoke. One multi-hit cast that continues through
-- see-through materials.
function Perception.IsSightBlocked(from, to)
    local hits = RaycastManager:CollisionRaycast(from, to, 5, MaterialFlags.MfSeeThrough, SIGHT_FLAGS)
    local count = #hits
    if count == 0 then
        return smokeBlocks(from, to)
    end
    local last = hits[count]
    local lastSeeThrough = materialPasses(last.material, MaterialFlags.MfSeeThrough)
    local dx, dy, dz = to.x - from.x, to.y - from.y, to.z - from.z
    local dist = math.sqrt(dx * dx + dy * dy + dz * dz)
    local endMargin = dist > 1e-3 and math.min(SIGHT_END_FRACTION, SIGHT_END_MAX_METRES / dist) or SIGHT_END_FRACTION
    local blocked = not lastSeeThrough and last.fraction >= 0 and last.fraction < 1.0 - endMargin
    if blocked and last.fraction >= 1.0 - SIGHT_END_FRACTION then
        Stats.Add("sightEndCapBlocked")
    end
    if not blocked and (count > 1 or lastSeeThrough) then
        Stats.Add("sightSeeThrough")
        Log.Limited("see-through", string.format("sight passed %d see-through hit(s) (first material flags 0x%x at %.2f of the ray)",
            count, hits[1].material, hits[1].fraction))
    end
    return blocked or smokeBlocks(from, to)
end

-- How far along from -> to sight is stopped (0..1), or 2 when nothing stops it; no smoke test, no see-through pass.
-- For vehicle guns, which ignore a hit in the last metres (the target's own hull).
function Perception.SightFraction(from, to)
    local hit = RaycastManager:Raycast(from, to, SIGHT_FLAGS)
    if not hit or hit.fraction < 0 then
        return 2.0
    end
    return hit.fraction
end

-- Which soldier a hit point belongs to: the nearest one (not selfId) whose body column holds it - within 0.75 m
-- sideways, from just under the feet to above the head.
local function soldierAtHit(point, alive, selfId)
    local best, bestSq = nil, 0.75 * 0.75
    for _, other in ipairs(alive) do
        if other.id ~= selfId and not other.inVehicle then -- (a seat's soldier transform can be far off)
            local p = other.position
            local dy = point.y - p.y
            if dy >= -0.3 and dy <= 2.1 then
                local sq = (point.x - p.x) ^ 2 + (point.z - p.z) ^ 2
                if sq < bestSq then
                    best, bestSq = other, sq
                end
            end
        end
    end
    return best
end

-- A soldier (not self, not the target) in the line eye -> chest: a 0.4 m capsule 1 m above its feet, middle 90% of
-- the line. Stat only: compared with the native soldier test below.
local function soldierInLine(eye, chest, alive, selfId, targetId)
    local dx, dy, dz = chest.x - eye.x, chest.y - eye.y, chest.z - eye.z
    local lengthSq = math.max(dx * dx + dy * dy + dz * dz, 1e-4)
    for _, other in ipairs(alive) do
        if other.id ~= selfId and other.id ~= targetId and not other.inVehicle then
            local p = other.position
            local ox, oy, oz = p.x - eye.x, p.y + 1.0 - eye.y, p.z - eye.z
            local t = (ox * dx + oy * dy + oz * dz) / lengthSq
            if t > 0.05 and t < 0.95 then
                local px, py, pz = ox - dx * t, oy - dy * t, oz - dz * t
                if px * px + pz * pz < 0.4 * 0.4 and math.abs(py) < 0.9 then
                    return other
                end
            end
        end
    end
    return nil
end

-- The line of fire eye -> chest: "none" (the round reaches the target), "teammate" / "other" (a soldier in the line,
-- with that soldier), or "material". Casts from 0.6 m ahead of the eye, through penetrable materials; a hit within
-- 0.8 m of the chest is the target itself.
function Perception.TraceLineOfFire(eye, chest, alive, selfId, selfTeam, targetId)
    local delta = chest - eye
    local length = vector.magnitude(delta)
    if length < 1.5 then
        return "none", nil
    end
    local from = eye + delta * (0.6 / length)
    local span = length - 0.6
    Stats.Add("fireChecks")
    local penetrated = false
    -- (6th argument: the detailed query, which hits soldiers and detail geometry the way bullets do.)
    for _, hit in ipairs(RaycastManager:CollisionRaycast(from, chest, 5, MaterialFlags.MfPenetrable, FIRE_FLAGS, true)) do
        if hit.fraction >= 0 and hit.fraction <= 1 then
            if (1 - hit.fraction) * span < 0.8 then
                break -- the target
            end
            local soldier = soldierAtHit(hit.position, alive, selfId)
            if soldier then
                if soldier.id == targetId then
                    break
                end
                return soldier.team == selfTeam and "teammate" or "other", soldier
            end
            if not materialPasses(hit.material, MaterialFlags.MfPenetrable) then
                return "material", nil
            end
            penetrated = true
        end
    end
    -- (The capsule only checks the native result, as a stat - as a blocker it held fire far too often. Sampled 1 in 10.)
    capsuleSample += 1
    if capsuleSample % 10 == 0 then
        Stats.Add(soldierInLine(eye, chest, alive, selfId, targetId) and "fireCapsuleDisagree" or "fireCapsuleAgree")
    end
    if penetrated then
        Stats.Add("firePenetrable")
    end
    return "none", nil
end

-- Whether sight or the line of fire (a soldier in the way, or a material bullets don't pass) blocks bot's shot at target.
-- This is also what keeps bots from shooting teammates.
function Perception.IsShotBlocked(bot, eye, chest, alive, target)
    if Perception.IsSightBlocked(eye, chest) then
        return true
    end
    local player = bot.player
    local fire, blocker = Perception.TraceLineOfFire(eye, chest, alive, player.id, player.teamId, target.id)
    if fire == "none" then
        return false
    end
    local kind = fire == "teammate" and "fireTeammate" or fire == "other" and "fireOtherSoldier" or "fireMaterial"
    Stats.Add(kind)
    Stats.Add(kind .. "_team" .. tostring(player.teamId))
    Log.Limited("holds fire", string.format("%s holds fire on %s at %.1f m - %s%s in the line", bot.name, tostring(target.player.name),
        vector.magnitude(chest - eye), fire == "teammate" and "teammate" or fire == "other" and "another soldier" or "non-penetrable material",
        blocker and (" " .. tostring(blocker.player.name)) or ""))
    return true
end

return Perception
