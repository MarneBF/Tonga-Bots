-- Rush: attackers arm an MCOM, defenders defuse an armed one or guard the ones the attackers can arm; between sectors
-- both sides go to the nearest live objective inside their combat area. Arming / defusing is the game's own
-- interaction: stand within reach, face it, hold interact for the data's HoldToInteractTime.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Steering = require('../Movement/Steering')
local Navigator = require('../Movement/Navigator')
local Routes = require('../Movement/Routes')
local Perception = require('../Combat/Perception')
local Water = require('../Movement/Water')
local Grenades = require('../Combat/Grenades')
local Mcoms = require('Mcoms')
local GameMode = require('GameMode')

local Rush = {}

-- Airborne: a defender's defuse hold (s) before it lets go and tries again (the whole 30 s fuse is ~2 of these).
local AIRBORNE_DEFUSE_HOLD = 15.0
-- Airborne's defuse: where a defender starts holding (m) - the game took a human's hold from 4.1 m.
local AIRBORNE_DEFUSE_REACH = 4.0
-- Airborne's defuse: a hold not pressed for this long (s) is broken (the game's TimeToKeepAlive 0.25 s).
local AIRBORNE_HOLD_GAP = 0.2
-- Rush.PushTo (also shared with Cover.lua): repath interval, failure backoff, straight-line probe cooldown, and goal shift.
local PUSH_REPATH_PERIOD = 4.0
local PUSH_FAIL_RETRY = 2.0
local PUSH_STRAIGHT_COOLDOWN = 0.5
local PUSH_GOAL_SHIFT = 3.0
local SIDE_MOVE_TIMEOUT = 4.5 -- s before rotating to the next MCOM side when blocked
local SIDE_MOVE_SNAP_MAX = 1.2 -- m max horizontal snap drift for MCOM side stand spots
local SIDE_MOVE_MAX_TARGET_DIST = 1.85 -- m max distance from MCOM for a snapped side stand spot
local SIDE_MOVE_HOLD_MAX_DIST = 2.0 -- m max distance from MCOM to start holding interact from a side stand
local SIDE_MOVE_MAX_TRIES = 4 -- max side rotations before resetting side-move state

local OBSTACLE_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)
local TWO_PI = 2 * math.pi
-- A hit in the last 2% of a probe counts as none.
local PROBE_REACH = 0.98

-- An attacker whose MCOM can be armed keeps walking to it while fighting an enemy further than this (m); a closer one
-- is fought standing (walking while firing ruins the hit rate up close, and attackers that stopped stalled short).
Rush.ATTACKER_PUSH_MIN_RANGE = 40.0
-- Of those, the share that are "aggressive" (drawn each life): no new cover at all; the others only below 40% health.
local AGGRESSIVE_ATTACKER_RATIO = 0.5

-- One soldier at the button: key -> { playerId, distance, at } (see the claim rule below).
local claims = {}
-- What one bot learned about how close the game wants it, per objective: key -> metres.
local learnedReach = {}
local floorChecked = {} -- objective key -> true: its "floor check" line is logged (once per objective)

-- Levels (part of the level path) whose objectives the navmesh can't reach, where recorded routes are used
-- (Movement/Routes.lua). Devastation's gallery MCOM is a navmesh island reached only over rubble.
local ROUTE_LEVELS = { "MP_Devastation" }

local function routesForLevel()
    local level = tostring(Game:GetMapName())
    for _, part in ipairs(ROUTE_LEVELS) do
        if level:find(part, 1, true) then
            return true
        end
    end
    return false
end
-- Outer guard spots taken: { x, z, untilAt }, the newest 64.
local outerSpots = {}
local outerNext = 1
-- Smokes on armed objectives (Rush.DefuseSmoke): key -> Clock.now of the last one.
local smokedAt = {}

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

function Rush.Reset()
    claims, learnedReach, outerSpots, smokedAt, floorChecked = {}, {}, {}, {}, {}
    outerNext = 1
end

-- Per-bot Rush state (bot.objective.rush), kept across lives. split / role are drawn once so the bot's spot is stable.
function Rush.NewState()
    return {
        key = nil,               -- the objective (Mcoms key)
        retarget = 0.0,
        hold = 0.0,              -- seconds interact has been held at it (0 while walking or guarding)
        split = math.random(1, 1000), -- which of a sector's objectives this bot takes
        role = math.random() < 0.33 and 1 or 2, -- guards: 1 ring at it, 2 outer spot
        ringBearing = math.random() * TWO_PI,
        ringRadius = 4 + math.random() * 3,
        outerFor = nil, outerUntil = 0.0, outer = nil,
        reachFor = nil, reach = 2.5,
        sideActive = false, side = 0.0,
        ringTime = 0.0,
        next = nil, nextTimer = 0.0, nextLogged = nil,
        -- This life: aggressive attacker (no new cover while pushing), and whether its push was logged.
        aggressive = math.random() < AGGRESSIVE_ATTACKER_RATIO,
        pushLogged = false,
    }
end

local function find(key)
    for _, m in ipairs(Mcoms.List()) do
        if m.key == key then
            return m
        end
    end
    return nil
end

-- While fighting, a defender keeps moving to its own armed objective (over 2 m away) instead of holding position, or it
-- never gets to defuse. True when it set a move this tick. bot.objective.rush.push: { request, path, goal, repath }.
local PUSH_RANGE = 120.0

-- Walks at point with forward / strafe against the body's facing, the view left on the fight. False when there's
-- nowhere to step (on it, no facing, water ahead).
local function stepToward(bot, transform, point)
    local feet = transform.trans
    local dx, dz = point.x - feet.x, point.z - feet.z
    local d = math.sqrt(dx * dx + dz * dz)
    local f, r = transform.forward, transform.right
    local rowF, rowR = math.sqrt(f.x * f.x + f.z * f.z), math.sqrt(r.x * r.x + r.z * r.z)
    if d < 0.5 or rowF < 1e-3 or rowR < 1e-3 then
        return false
    end
    if not bot.steer.water.swimming and not Water.InWater(feet.x, feet.y, feet.z)
        and Water.IsWaterAt(feet.x + dx / d * 1.5, feet.y, feet.z + dz / d * 1.5) then
        return false -- not into the water
    end
    bot.move.forward = (dx * f.x + dz * f.z) / (d * rowF)
    bot.move.strafe = -(dx * r.x + dz * r.z) / (d * rowR) -- (as Cover's stepToward: strafe against row 0)
    bot.move.sprint = false
    return true
end

function Rush.PushWhileFighting(bot, transform, deltaTime)
    local feet = transform.trans
    local team = bot.player.teamId
    local armed = Mcoms.NearestArmedOwn(team, feet, PUSH_RANGE)
    if not armed or flat(armed.position, feet) <= 2 then
        Rush.StopPushing(bot)
        return false
    end
    return Rush.PushTo(bot, transform, armed.position, deltaTime)
end

-- The push itself: along its own navmesh path to `goal`, as forward / strafe so the aim stays on the enemy.
-- Also how a bot gets to its cover spot (Cover.lua). True when it set a move this tick.
function Rush.PushTo(bot, transform, goal, deltaTime)
    local state = bot and bot.objective and bot.objective.rush
    if not state or not goal then
        return false
    end
    local feet = transform.trans
    local push = state.push
    if not push then
        push = { request = 0, requestGoal = nil, path = {}, goal = goal, repath = 0.0, retryTimer = 0.0, straightCooldown = 0.0 }
        state.push = push
    end
    push.repath = math.max(0.0, (push.repath or 0.0) - deltaTime)
    push.retryTimer = math.max(0.0, (push.retryTimer or 0.0) - deltaTime)
    push.straightCooldown = math.max(0.0, (push.straightCooldown or 0.0) - deltaTime)
    -- Goal shifted materially: cancel any in-flight search for the old target, drop stale waypoints, and reset backoff.
    if push.goal and flat(goal, push.goal) > PUSH_GOAL_SHIFT then
        if push.request ~= 0 then
            NavMesh:CancelPath(push.request)
            push.request = 0
            push.requestGoal = nil
        end
        push.path = {}
        push.goal = goal
        push.repath = 0.0
        push.retryTimer = 0.0
        push.straightCooldown = 0.0
    end
    if push.request ~= 0 then
        local result, waypoints = NavMesh:TakePath(push.request)
        if result == "ready" or result == "partial" then
            local reqGoal = push.requestGoal
            push.request, push.requestGoal = 0, nil
            if reqGoal and flat(goal, reqGoal) <= PUSH_GOAL_SHIFT then
                local usable = waypoints or {}
                while #usable > 0 and flat(usable[1], feet) < 1.5 do
                    table.remove(usable, 1)
                end
                push.path = usable
                if #usable == 0 then
                    push.retryTimer = PUSH_FAIL_RETRY
                else
                    push.retryTimer = 0.0
                    push.straightCooldown = 0.0
                end
            end
        elseif result ~= "pending" then
            push.request, push.requestGoal = 0, nil
            push.retryTimer = PUSH_FAIL_RETRY
        end
    end
    -- (Re)plan when idle and off failure backoff, every PUSH_REPATH_PERIOD s or with no path.
    if push.request == 0 and push.retryTimer <= 0.0 and (#push.path == 0 or push.repath <= 0.0) then
        local req = NavMesh:RequestPath(feet, goal, math.random(1, 1073741823)) or 0
        push.request = req
        push.requestGoal = req ~= 0 and goal or nil
        push.goal = goal
        push.repath = PUSH_REPATH_PERIOD
        if req == 0 then
            push.retryTimer = PUSH_FAIL_RETRY
        end
    end
    while #push.path > 0 and flat(push.path[1], feet) < 1.5 do
        table.remove(push.path, 1)
    end
    local nextPoint = push.path[1]
    if not nextPoint then
        if push.straightCooldown > 0.0 then
            return false
        end
        if not NavMesh:CanGoStraight(feet, goal) then
            push.straightCooldown = PUSH_STRAIGHT_COOLDOWN
            return false -- no path yet and no straight line: hold
        end
        nextPoint = goal
    end
    return stepToward(bot, transform, nextPoint)
end

-- Smoke on the defender's own armed objective before it goes in with an enemy in view: objective 6-25 m away, enemy
-- over 8 m away; one smoke per objective every 15 s across the team.
-- True when the bot started one (Grenades runs it).
function Rush.DefuseSmoke(bot, soldier, feet, target)
    local armed = Mcoms.NearestArmedOwn(bot.player.teamId, feet, 25)
    if not armed or not target then
        return false
    end
    local armedDistance, enemyDistance = flat(armed.position, feet), flat(target.position, feet)
    if armedDistance <= 6 or enemyDistance <= 8 or Clock.now - (smokedAt[armed.key] or -1e9) < 15 then
        return false
    end
    if not Grenades.SmokeAt(bot, soldier, armed.position, string.format("smoke on the armed MCOM %.0f m away", armedDistance)) then
        return false
    end
    smokedAt[armed.key] = Clock.now
    Stats.Add("defuseSmokes")
    return true
end

-- Drops the push path and cancels its pending search (a search nobody collects stays queued).
function Rush.StopPushing(bot)
    local push = bot and bot.objective and bot.objective.rush and bot.objective.rush.push
    if push and push.request and push.request ~= 0 then
        NavMesh:CancelPath(push.request)
        push.request = 0
    end
    if bot and bot.objective and bot.objective.rush then
        bot.objective.rush.push = nil
    end
end

-- Clears pending push paths and any active MCOM claim owned by this bot.
-- The guard spot 12-30 m out on the enemy's side (within 70 degrees of the direction from the objective to their mean
-- position), 6 m from other guards' spots, cover toward them preferred. Only a third of the guards hold the ring at
-- the objective, so the team doesn't pack into one spot.
local function pickOuterSpot(bot, state, m, team, alive)
    local ex, ez, enemies = 0, 0, 0
    for _, other in ipairs(alive) do
        if other.team ~= team and other.team ~= 0 and flat(other.position, m.position) <= 200 then
            ex += other.position.x
            ez += other.position.z
            enemies += 1
        end
    end
    local threatAngle = enemies > 0 and math.atan2(ez / enemies - m.position.z, ex / enemies - m.position.x) or state.ringBearing
    local tx, tz = math.cos(threatAngle), math.sin(threatAngle)
    local bestScore, found = math.huge, nil
    for _ = 1, 6 do
        local angle = threatAngle + (math.random() - 0.5) * 2.44
        local radius = 12 + math.random() * 18
        local onMesh = NavMesh:Snap(vector.create(m.position.x + math.cos(angle) * radius, m.position.y + 1, m.position.z + math.sin(angle) * radius))
        if onMesh and math.abs(onMesh.y - m.position.y) <= 6 then
            local score = math.random()
            for _, o in ipairs(outerSpots) do
                if o.untilAt > Clock.now and math.sqrt((o.x - onMesh.x) ^ 2 + (o.z - onMesh.z) ^ 2) < 6 then
                    score += 5
                end
            end
            if RaycastManager:Raycast(onMesh + vector.create(0, 0.8, 0), onMesh + vector.create(tx * 2.5, 0.8, tz * 2.5), OBSTACLE_FLAGS, PROBE_REACH) then
                score -= 3
            end
            if score < bestScore then
                bestScore, found = score, onMesh
            end
        end
    end
    state.outerFor = m.key
    state.outerUntil = Clock.now + 20 + math.random() * 10
    state.outer = found
    if found then
        outerSpots[outerNext] = { x = found.x, z = found.z, untilAt = state.outerUntil }
        outerNext = outerNext % 64 + 1
        Stats.Add("mcomOuterSpots")
        Log.Limited("mcom outer", string.format("%s (team %d) guarding the MCOM at [%.0f, %.0f] from [%.0f, %.0f] %.1f m out toward %d enemies",
            bot.name, team, m.position.x, m.position.z, found.x, found.z, flat(found, m.position), enemies))
    end
end

-- The bot's objective this tick (state.key; nil between sectors or when retreating), re-picked when it stops being a
-- task and every 3 s. Returns it and the team rules (defender, isArmed, isDefuse) Rush.Update uses.
local function chooseTarget(bot, feet, deltaTime)
    local mcoms = Mcoms.List()
    local team = bot.player.teamId
    local o = bot.objective
    local state = o.rush
    local attackerTeam, defenderTeam = Mcoms.Teams()
    local defender = team ~= attackerTeam
    local function isArmed(m)
        return Mcoms.IsArmed(m, defenderTeam)
    end
    -- Attackers: arm where their arming interaction is usable, else guard an armed one until it blows. Defenders: defuse
    -- where their defusing interaction is usable (= armed), else guard the objectives the attackers can arm right now.
    local function isTask(m)
        if not defender then
            return (m.kind == 1 and m.usable[team]) or isArmed(m)
        end
        if m.kind == 2 then
            return m.usable[team]
        end
        return m.usable[attackerTeam]
    end
    local function isDefuse(m)
        return defender and m.kind == 2 and m.usable[team]
    end

    state.retarget -= deltaTime
    local target = find(state.key)
    -- On the game's own retreat list (the HUD's "fall back"): no guarding or defusing at the lost sector - straight to
    -- the gap move below.
    local retreating = o.retreating
    if retreating then
        target = nil
        state.key = nil
    end
    local anyDefuse = false
    for _, m in ipairs(mcoms) do
        anyDefuse = anyDefuse or isDefuse(m)
    end
    -- An objective just got armed: a defender drops what it guards for the defuse now, not on the next 3 s pick.
    local stillValid = target ~= nil and isTask(target) and not (defender and anyDefuse and not isDefuse(target))
    if not retreating and (not stillValid or state.retarget <= 0) then
        state.retarget = 3.0
        local best, bestDistance = nil, math.huge
        if defender then -- defuse first, nearest
            for _, m in ipairs(mcoms) do
                local d = flat(m.position, feet)
                if isDefuse(m) and d < bestDistance then
                    best, bestDistance = m, d
                end
            end
        end
        if not best then
            -- Half the bots each way, by the bot's own number, so a team splits over the sector's two objectives
            -- (picking the nearest sends everyone into a kill zone on some maps).
            local candidates = {}
            for _, m in ipairs(mcoms) do
                if isTask(m) and not isDefuse(m) then
                    table.insert(candidates, m)
                end
            end
            table.sort(candidates, function(a, b)
                return a.key < b.key
            end)
            if #candidates > 0 then
                best = candidates[state.split % #candidates + 1]
            end
        end
        if best and best.key ~= state.key then
            local what = defender and (isDefuse(best) and "DEFUSE" or "guard") or (isArmed(best) and "guard it while ARMED" or "ARM")
            Stats.Add("mcomPicks")
            Log.Limited("mcom pick", string.format("%s (team %d, %s) -> objective at [%.0f, %.0f] %.0f m away: %s", bot.name, team,
                defender and "defending" or "attacking", best.position.x, best.position.z, flat(best.position, feet), what))
            state.hold = 0
        end
        state.key = best and best.key or nil
        target = best
    end
    return target, defender, isArmed, isDefuse
end

function Rush.Update(bot, transform, deltaTime, alive)
    local mcoms = Mcoms.List()
    local team = bot.player.teamId
    if #mcoms == 0 or (team ~= 1 and team ~= 2) then
        return false
    end
    local o = bot.objective
    local state = o.rush
    local feet = transform.trans
    local target, defender, isArmed, isDefuse = chooseTarget(bot, feet, deltaTime)

    if not target then
        -- Between sectors: the nearest live objective inside this team's combat area (defenders fall back, attackers
        -- move up). Re-picked every 3 s.
        state.nextTimer -= deltaTime
        if state.nextTimer <= 0 or not state.next then
            state.nextTimer = 3.0
            state.next = nil
            local bestNext = math.huge
            for _, m in ipairs(mcoms) do
                if m.kind == 1 and not m.destroyed and not Game:IsOutsideCombatArea(m.position, team) then
                    local d = flat(m.position, feet)
                    if d < bestNext then
                        bestNext = d
                        state.next = m.position
                    end
                end
            end
        end
        if not state.next then
            return false
        end
        local next = state.next
        local dn = flat(next, feet)
        local nextKey = string.format("%.0f:%.0f", next.x, next.z)
        if state.nextLogged ~= nextKey then
            state.nextLogged = nextKey
            Stats.Add("sectorMoves")
            Log.Limited("rush next", string.format("%s (team %d) -> %s to the nearest objective inside its combat area (not destroyed) at [%.0f, %.0f] %.0f m away",
                bot.name, team, defender and "FALL BACK" or "MOVE UP", next.x, next.z, dn))
        end
        o.why = (defender and "fall back to" or "move up to") .. " the next sector's objective"
        o.activity = string.format("%s (%.0f m)", o.why, dn)
        if dn > 12 then
            Navigator.NavigateTo(bot, transform, next, deltaTime, dn > 20, false, "rush")
        else
            Steering.Hold(bot) -- there: wait for it to switch on
        end
        return true
    end

    local toArmOrDefuse = defender and isDefuse(target) or (not defender and target.kind == 1 and target.usable[team] == true)
    local d = flat(target.position, feet)
    -- On the objective's own floor (1.5 m under to 2.5 m over): from the floor below, the flat distance says "at the
    -- button" but the game never takes it. Off its floor a bot neither claims nor holds; it keeps walking up to it.
    local dy = target.position.y - feet.y
    local onItsFloor = dy >= -1.5 and dy <= 2.5
    -- Where attackers going to arm are (ticks by distance to their objective): how far the push gets.
    if not defender and toArmOrDefuse then
        Stats.Add(d < 10 and "rushArmTicksUnder10" or d < 30 and "rushArmTicks10to30" or d < 60 and "rushArmTicks30to60"
            or d < 120 and "rushArmTicks60to120" or "rushArmTicksOver120")
    end
    -- One soldier at the button: the bot doing it claims it (renewed every tick within 4 m); others guard unless a full
    -- metre closer than a fresh claimant, so two bots side by side don't keep swapping and restarting the hold.
    -- (Not "yield to any claimant flagged holding": a claimant that stopped holding inside 4 m - fighting - kept
    -- refreshing the claim with holding = true, and every attacker at the MCOM yielded to it; 15,590 yields and 1 arm try
    -- in 7 min of Arctic Fjord Rush, against 314-1,150 yields and 1-2 arms a round on main.)
    if toArmOrDefuse then
        local claim = claims[target.key]
        local claimantAlive = claim ~= nil and Perception.Find(alive, claim.playerId) ~= nil
        if claim and claim.playerId ~= bot.player.id and claimantAlive and Clock.now - claim.at < 0.5 and claim.distance <= d + 1 then
            toArmOrDefuse = false
            Stats.Add("mcomYields")
        elseif d < math.min(target.useRadius, 4) and onItsFloor then -- (a claim from 6.5 m made the rest wait on a bot still out of range)
            claims[target.key] = { playerId = bot.player.id, distance = d, at = Clock.now }
        end
    end
    local outer = not toArmOrDefuse and state.role == 2
    if outer and (state.outerFor ~= target.key or Clock.now > state.outerUntil) then
        pickOuterSpot(bot, state, target, team, alive)
    end
    local useOuter = outer and state.outer ~= nil
    local stand
    if toArmOrDefuse and state.sideActive then
        if state.sideStandFor ~= target.key or state.sideStandBearing ~= state.side or not state.sideStand then
            local raw = vector.create(target.position.x + math.cos(state.side) * 1.4, target.position.y, target.position.z + math.sin(state.side) * 1.4)
            local snapped = NavMesh and NavMesh.Snap and NavMesh:Snap(raw + vector.create(0, 1.0, 0)) or nil
            if snapped and flat(snapped, raw) <= SIDE_MOVE_SNAP_MAX
                and flat(snapped, target.position) <= SIDE_MOVE_MAX_TARGET_DIST
                and math.abs(snapped.y - target.position.y) <= 2.0 then
                state.sideStand = snapped
            else
                state.sideStand = raw
            end
            state.sideStandFor = target.key
            state.sideStandBearing = state.side
        end
        stand = state.sideStand
    elseif toArmOrDefuse then
        stand = target.position
    elseif useOuter then
        stand = state.outer
    else
        stand = vector.create(target.position.x + math.cos(state.ringBearing) * state.ringRadius, target.position.y,
            target.position.z + math.sin(state.ringBearing) * state.ringRadius)
    end
    local ds = flat(stand, feet)
    -- Use range: the data's UseWithinRadius (6.5 m) is wider than the game's real reach. Start at 2.5 m and step 1 m
    -- closer after each refused hold (down to 1.5 m), learned per objective. Airborne's defuse starts at 4 m.
    local airborneDefuse = defender and toArmOrDefuse and GameMode.IsAirborne()
    if state.reachFor ~= target.key then
        state.reachFor = target.key
        state.reach = learnedReach[target.key]
            or (airborneDefuse and AIRBORNE_DEFUSE_REACH or math.min(2.5, math.max(1.8, target.useRadius - 1)))
        state.sideActive = false
        state.sideTries = 0
        state.sideStartedAt = nil
        state.sideStand = nil
        state.sideStandFor = nil
        state.sideStandBearing = nil
    elseif learnedReach[target.key] then
        state.reach = math.min(state.reach, learnedReach[target.key])
    end
    local inUseRange = false
    if toArmOrDefuse and d <= state.reach and not onItsFloor then
        Stats.Add("mcomWrongFloorTicks")
        if state.wrongFloorFor ~= target.key then
            state.wrongFloorFor = target.key
            Log.Limited("mcom wrong floor", string.format("%s is %.1f m across from the %s at [%.0f, %.0f] but on another floor (%.1f m %s it) - going up to it, not holding",
                bot.name, d, GameMode.ObjectiveName(), target.position.x, target.position.z, math.abs(dy), dy > 0 and "under" or "over"))
        end
        -- Once per objective: is there navmesh on its floor at all (the path's goal)? Snapped from 1 m over it.
        if not floorChecked[target.key] then
            floorChecked[target.key] = true
            local onMesh = NavMesh:Snap(target.position + vector.create(0, 1, 0))
            Log.Info(string.format("MCOM [%.0f, %.1f, %.0f] floor check: navmesh under it %s", target.position.x, target.position.y,
                target.position.z, onMesh and string.format("at y %.1f, %.1f m across (%s)", onMesh.y, flat(onMesh, target.position),
                    math.abs(onMesh.y - target.position.y) <= 2.5 and "its own floor - the path should reach it" or "another floor - its floor has no navmesh")
                    or "none"))
        end
    elseif toArmOrDefuse and d <= state.reach then
        -- A clear line from the eye (the data's TestIfOccluded), ending 0.6 m short: the interaction point sits on the
        -- objective's own model, which would block a ray ending on it.
        local eye = feet + vector.create(0, Perception.EyeHeight(0), 0)
        local toPoint = target.position - eye
        local length = vector.magnitude(toPoint)
        local point = length > 0.6 and eye + toPoint * ((length - 0.6) / length) or eye
        -- (Airborne's defuse: no ray within 3 m - its point sits on the gun, and the ray from where the human stood hit it.)
        inUseRange = d <= (airborneDefuse and 3.0 or 1.8) or RaycastManager:Raycast(eye, point, OBSTACLE_FLAGS, PROBE_REACH) == nil
    end
    if toArmOrDefuse and state.sideActive then
        inUseRange = flat(stand, feet) <= 0.7 and d <= SIDE_MOVE_HOLD_MAX_DIST and onItsFloor -- moving round the objective: only once at the new spot and in reach
        if not inUseRange and state.sideStartedAt and Clock.now - state.sideStartedAt >= SIDE_MOVE_TIMEOUT then
            local tries = (state.sideTries or 0) + 1
            if tries >= SIDE_MOVE_MAX_TRIES then
                state.sideActive = false
                state.sideTries = 0
                state.sideStartedAt = nil
                state.sideStand = nil
            else
                state.sideTries = tries
                state.side += 1.5708
                state.sideStartedAt = Clock.now
            end
        end
    end
    -- At the end of a recorded route on the objective's floor: hold from there (up to 4 m); walking on from a route's
    -- end can stall the bot and hand it back to the navmesh.
    local route = bot.nav and bot.nav.route
    if toArmOrDefuse and not inUseRange and onItsFloor and d <= 4 and route and route.arrived then
        inUseRange = true
        Stats.Add("mcomHoldsFromRouteEnd")
    end
    local reach = toArmOrDefuse and (inUseRange and math.huge or 0) or 2.0
    -- A guard spot it can't reach (inside a rock, behind a wall): after 6 s within 8 m of it, guard from here (an outer
    -- spot is re-picked).
    if not toArmOrDefuse and ds < 8 and ds > reach then
        state.ringTime += deltaTime
    elseif ds <= reach or toArmOrDefuse then
        state.ringTime = 0
    end
    local ringGiveUp = not toArmOrDefuse and state.ringTime > 6
    if ringGiveUp and useOuter then
        state.outerUntil = 0
        state.ringTime = 0
        ringGiveUp = false
    end
    local what = toArmOrDefuse and (defender and "defuse" or "arm") or (isArmed(target) and not defender and "guard (armed)" or "guard")
    local name = GameMode.ObjectiveName()
    o.why = string.format("%s the %s at [%.0f, %.0f]", what, name, target.position.x, target.position.z)
    if ds > reach and not ringGiveUp then
        state.hold = 0
        o.activity = string.format("to %s (%.0f m)", what, ds)
        -- (A defender going to defuse doesn't sprint the last 40 m: the gun is up for the guards.)
        local sprint = ds > ((defender and toArmOrDefuse) and 40 or 15)
        -- Where the navmesh can't get it there (wrong floor, or stuck on the way), a recorded route can
        -- (Movement/Routes.lua). Navmesh first; the route only fills the gap.
        local routesOn = routesForLevel()
        if routesOn and toArmOrDefuse and (not onItsFloor and d <= 6 or (bot.steer.stuckStreak or 0) >= 3) then
            Routes.Want(bot, stand, onItsFloor and "stuck on the way to the MCOM" or "on another floor than the MCOM")
        end
        local following, joinPoint = false, nil
        if routesOn then
            following, joinPoint = Routes.Follow(bot, transform, stand, deltaTime, sprint)
        end
        if not following then
            Navigator.NavigateTo(bot, transform, joinPoint or stand, deltaTime, sprint, false, "rush")
        end
        return true
    end
    Steering.Face(bot, transform, target.position.x - feet.x, target.position.z - feet.z, deltaTime)
    if not toArmOrDefuse then
        state.hold = 0
        o.activity = what .. " at its spot"
        Stats.Add("mcomGuardTicks")
        return true -- guarding: hold here, facing it (the threat scan turns the bot when someone shows up)
    end
    -- At the button: crouched for the whole hold, and first a smoke 2 m toward the objective if the bot carries one
    -- (once per objective per 15 s, shared with the defuse-run smoke). The hold starts after the throw.
    bot.wantCrouch = true
    Stats.Add("mcomCrouchedHoldTicks")
    if state.hold <= 0 and Clock.now - (smokedAt[target.key] or -1e9) >= 15 then
        local tx, tz = target.position.x - feet.x, target.position.z - feet.z
        local tl = math.max(math.sqrt(tx * tx + tz * tz), 0.1)
        local point = vector.create(feet.x + tx / tl * 2, feet.y, feet.z + tz / tl * 2)
        if Grenades.SmokeAt(bot, bot.player.soldier, point, defender and "smoke at the MCOM before defusing" or "smoke at the MCOM before arming") then
            smokedAt[target.key] = Clock.now
            Stats.Add("mcomButtonSmokes")
            Log.Limited("mcom smoke", string.format("%s smoke 2 m toward the MCOM before %s it at [%.0f, %.0f]", bot.name,
                defender and "defusing" or "arming", target.position.x, target.position.z))
            return true
        end
    end
    -- Hold the button for the hold time (+1.5 s margin), then let go briefly and try again.
    -- Airborne's defuse: held without letting go - any release resets the progress (TimeToKeepAlive 0.25 s). Its time is
    -- 5 * (1 + armed s / 30) s, locked at the first hold (EBX Airborne_Interaction).
    local continuous = airborneDefuse
    -- A hold broken for longer than AIRBORNE_HOLD_GAP (the game has dropped it): counted from 0 again.
    if continuous and state.hold > 0 and Clock.now - (state.holdAt or 0) > AIRBORNE_HOLD_GAP then
        Stats.Add("defuseHoldBreaks")
        Log.Limited("defuse hold break", string.format("%s's defuse hold at the %s was broken for %.2f s after %.1f s - the game starts it over; holding again",
            bot.name, name, Clock.now - (state.holdAt or 0), state.hold))
        state.hold = 0
    elseif not continuous and state.hold > 0 and Clock.now - (state.holdAt or 0) >= 0.5 then
        state.hold = 0
    end
    state.holdAt = Clock.now
    if continuous then
        state.defuseHoldUntil = Clock.now + AIRBORNE_HOLD_GAP -- (Rush.HoldingDefuse: Combat keeps the hold)
    end
    state.hold += deltaTime
    local cycle = continuous and AIRBORNE_DEFUSE_HOLD or target.holdTime + 2.0
    if state.hold > cycle then
        state.hold = 0
        -- A whole hold and it's still ours to arm / defuse: the game didn't take it from here - closer.
        local before = state.reach
        state.reach = math.max(1.5, math.min(state.reach, d) - 1)
        learnedReach[target.key] = state.reach
        Stats.Add("mcomCloseIns")
        -- Already as close as it goes: the objective's own model blocks this side. Move 90 degrees round it, 1.4 m out,
        -- and on round after each further failure (capped at SIDE_MOVE_MAX_TRIES so an unreachable side cannot loop).
        if before <= 1.51 and (d <= 2.0 or state.sideActive == true) then
            local wasSide = state.sideActive == true
            local tries = wasSide and ((state.sideTries or 0) + 1) or 1
            if tries >= SIDE_MOVE_MAX_TRIES then
                state.sideActive = false
                state.sideTries = 0
                state.sideStartedAt = nil
                state.sideStand = nil
            else
                state.side = wasSide and state.side + 1.5708 or math.atan2(feet.z - target.position.z, feet.x - target.position.x) + 1.5708
                state.sideActive = true
                state.sideTries = tries
                state.sideStartedAt = Clock.now
                state.sideStand = nil
                Stats.Add("mcomSideMoves")
                Log.Limited("mcom side", string.format("%s refused at %.1f m - trying another side of the MCOM (bearing %.2f rad)", bot.name, d, state.side))
            end
        end
        -- (With the slot in hand: 8 = the game started the interaction and it didn't finish; 0/1 = it never started.)
        local weapons = bot.player.soldier and bot.player.soldier.weaponsComponent
        Log.Limited("mcom close in", string.format("%s held interact %.1f s from %.1f m and the %s did not take it (slot %s in hand) - use range %.1f -> %.1f m",
            bot.name, continuous and cycle - 0.5 or target.holdTime + 1.5, d, name, tostring(weapons and weapons.currentWeaponSlot), before, state.reach))
    end
    bot.action.interact = state.hold < (continuous and cycle - 0.5 or target.holdTime + 1.5)
    o.activity = string.format("holding interact to %s (%.1f of %.1f s, %.1f m)", what, state.hold, target.holdTime, d)
    if state.hold < deltaTime * 1.5 then
        Stats.Add(defender and "mcomDefuseTries" or "mcomArmTries")
        Log.Limited(defender and "mcom defuse" or "mcom arm", string.format("%s holding interact at the %s (%s, %.1f m, hold %.1f s)",
            bot.name, name, what, d, target.holdTime))
    end
    Stats.Add("interactTicks")
    return true
end

-- True while the bot is in an Airborne defuse hold: Combat runs the objective first, since any other action dropping
-- interact for over 0.25 s restarts the defuse.
function Rush.HoldingDefuse(bot)
    local state = bot.objective and bot.objective.rush
    return state ~= nil and state.hold > 0 and Clock.now < (state.defuseHoldUntil or 0)
end

-- Within this distance of its MCOM an attacker with an enemy in view goes for the button (Rush.Commit).
local ARM_COMMIT_RANGE = 6.0

-- The MCOM an attacker is to arm (re-picked at once when the last one went). nil for a defender, on a retreat, or
-- while the only objective is armed (the attackers guard it).
function Rush.AttackTarget(bot, feet)
    if not (bot.objective and bot.objective.rush) or not GameMode.IsRushLike() then
        return nil
    end
    local target, defender = chooseTarget(bot, feet, 0)
    if defender or not target or target.kind ~= 1 or not target.usable[bot.player.teamId] then
        return nil
    end
    return target
end

function Rush.IsAggressiveAttacker(bot)
    local rush = bot.objective and bot.objective.rush
    return rush ~= nil and rush.aggressive == true
end

-- While fighting, an attacker keeps walking to its MCOM, aiming and firing (Rush.PushTo); stops within ARM_COMMIT_RANGE.
-- True when it set a move this tick.
function Rush.AttackerPush(bot, transform, deltaTime)
    local feet = transform.trans
    local target = Rush.AttackTarget(bot, feet)
    if not target or flat(target.position, feet) <= ARM_COMMIT_RANGE then
        Rush.StopPushing(bot)
        return false
    end
    if not Rush.PushTo(bot, transform, target.position, deltaTime) then
        return false
    end
    local state = bot.objective.rush
    Stats.Add(state.aggressive and "attackerPushTicksAggressive" or "attackerPushTicks")
    if not state.pushLogged then
        state.pushLogged = true
        Log.Limited("attacker push", string.format("%s (%s) pushes on to the MCOM at [%.0f, %.0f] %.0f m away while fighting", bot.name,
            state.aggressive and "aggressive" or "normal", target.position.x, target.position.z, flat(target.position, feet)))
    end
    return true
end

-- Rush with an enemy in view: true when the MCOM task should run instead of the fight - a bot already holding interact
-- (the hold must be unbroken), a defender within 6 m of its armed objective, or an attacker within ARM_COMMIT_RANGE.
function Rush.Commit(bot, transform, enemy)
    local o = bot.objective
    local feet = transform.trans
    local team = bot.player.teamId
    local enemyDistance = enemy and flat(enemy.position, feet) or math.huge
    local armed = Mcoms.NearestArmedOwn(team, feet, 25)
    local armedDistance = armed and flat(armed.position, feet) or math.huge
    -- It fights on the move to it (Rush.PushWhileFighting); within 6 m it goes for the button whatever the enemy does.
    local defuseRush = armed ~= nil and armedDistance <= 6
    -- Attackers fighting: how far from the nearest objective they can arm (with the walking ticks in Rush.Update).
    local attackerTeam = Mcoms.Teams()
    local nearest = math.huge
    if team == attackerTeam then
        for _, m in ipairs(Mcoms.List()) do
            if m.kind == 1 and m.usable[team] then
                local d = flat(m.position, feet)
                if d < nearest then
                    nearest = d
                end
            end
        end
        if nearest < math.huge then
            Stats.Add(nearest < 10 and "rushFightTicksUnder10" or nearest < 30 and "rushFightTicks10to30" or nearest < 60 and "rushFightTicks30to60"
                or nearest < 120 and "rushFightTicks60to120" or "rushFightTicksOver120")
        end
    end
    local holding = o.rush.hold > 0 and o.rush.key ~= nil and (Clock.now - (o.rush.holdAt or 0)) < 0.5
    -- An attacker within ARM_COMMIT_RANGE of its MCOM goes for the button with an enemy in view.
    local armRun = false
    if team == attackerTeam and not holding then
        local target = Rush.AttackTarget(bot, feet)
        armRun = target ~= nil and flat(target.position, feet) <= ARM_COMMIT_RANGE
    end
    local committing = holding or defuseRush or armRun
    if committing ~= o.rushCommitting then
        o.rushCommitting = committing
        if committing then
            Stats.Add(defuseRush and "defuseRuns" or armRun and "mcomArmRuns" or "mcomCommits")
            Log.Limited("mcom commit", string.format("%s %s with an enemy in view %.0f m away%s", bot.name,
                defuseRush and "DEFUSE RUN start" or armRun and "goes for the button" or "keeps holding interact at the MCOM", enemyDistance,
                defuseRush and string.format(" (armed MCOM %.0f m away)", armedDistance) or ""))
        end
    end
    return committing
end

-- A defender with its own objective armed within 120 m (a sprint covers it inside the fuse) and no enemy in view:
-- defuse before anything else. True while it drives the bot.
function Rush.DefuseFirst(bot, transform, deltaTime, alive)
    local feet = transform.trans
    local team = bot.player.teamId
    local armed = Mcoms.NearestArmedOwn(team, feet, 120)
    if not armed then
        return false
    end
    if Rush.Update(bot, transform, deltaTime, alive) then
        Stats.Add("defuseFirstTicks")
        return true
    end
    return false
end

-- Where the bot's Rush task points (for Targeting's hint), or nil.
function Rush.Hint(bot, transform)
    local m = find(bot.objective.rush.key)
    if m and m.enabled and not m.destroyed then
        return m.position -- (the objective picked on foot is kept in a seat; a disabled/destroyed one isn't pointed at)
    end
    -- A driver (seat 0) with no pick yet (the pick only runs on foot): the nearest active objective in its combat area.
    if bot.player.inVehicle and (bot.player.controlledEntryId or 0) == 0 then
        local team, feet = bot.player.teamId, transform.trans
        local attackerTeam, defenderTeam = Mcoms.Teams()
        local best, bestDistance = nil, math.huge
        for _, other in ipairs(Mcoms.List()) do
            if other.kind == 1 and other.enabled and not other.destroyed
                and (other.ownerTeam == attackerTeam or other.ownerTeam == 0)
                and not Game:IsOutsideCombatArea(other.position, team) then
                local d = flat(other.position, feet)
                if d < bestDistance then
                    best, bestDistance = other.position, d
                end
            end
        end
        if not best then
            for _, other in ipairs(Mcoms.List()) do
                if other.kind == 2 and other.enabled and other.usable[defenderTeam]
                    and not Game:IsOutsideCombatArea(other.position, team) then
                    local d = flat(other.position, feet)
                    if d < bestDistance then
                        best, bestDistance = other.position, d
                    end
                end
            end
        end
        if best then
            return best
        end
    end
    return bot.objective.rush.next
end

return Rush
