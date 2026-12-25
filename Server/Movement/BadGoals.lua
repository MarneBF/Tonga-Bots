-- Goals bots can't reach: no path from a bot on the navmesh, or paths that end within 6 m of it but 2+ m below (a roof).
-- Twice in a row for the same spot (3 m) marks it for 10 minutes; a marked goal is moved toward the bot at its level.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')

local BadGoals = {}

local KEEP = 600.0
local NEAR_FLAT_SQ = 9.0 -- m^2 (3 m horizontal radius)
local NEAR_DY = 2.5 -- m vertical tolerance
local SAME_FLOOR_DY = 1.85 -- m vertical band for pairing consecutive failures (matches Navigator FLOOR_MISMATCH_DY)
local ROOF_BELOW_MIN = 2.0 -- m below goal to classify as unreachable roof/ledge
local ROOF_FINISH_FLAT_SQ = 36.0 -- m^2 (6 m horizontal radius from goal)
local ISOLATION_MIN_PEER_DIST_SQ = 12.0 * 12.0 -- m^2 minimum distance from bot to peer for island check
local ISOLATION_SAMPLE_PEERS = 4 -- max distant on-mesh peers probed to confirm an isolated polygon
local ISOLATION_MIN_CONFIRMED = 2 -- minimum unreachable distant peers required on small peer lists
local ISOLATION_LARGE_TEAM_SIZE = 6 -- peer count threshold for requiring ISOLATION_LARGE_TEAM_MIN
local ISOLATION_LARGE_TEAM_MIN = 3 -- minimum unreachable distant peers required when >= ISOLATION_LARGE_TEAM_SIZE peers exist
local ISOLATION_STRIDE_TARGET = 8 -- max peer probes per isolation scan before striding
local list = {} -- { x, y, z, untilTime, belowY }

local function isIsolatedOnMesh(pos, peers)
    if not pos or not peers or not NavMesh or NavMesh.IsReachable == nil then
        return false
    end
    local count = #peers
    local minNeeded = count >= ISOLATION_LARGE_TEAM_SIZE and ISOLATION_LARGE_TEAM_MIN or ISOLATION_MIN_CONFIRMED
    if count < minNeeded then
        return false
    end
    local confirmedUnreachable = 0
    local step = count > ISOLATION_STRIDE_TARGET and math.max(1, math.floor(count / ISOLATION_STRIDE_TARGET)) or 1
    for i = 1, count, step do
        local entry = peers[i]
        if entry and not entry.inVehicle then
            local p = entry.position
            local px = p and p.x or entry.x
            local py = p and p.y or entry.y
            local pz = p and p.z or entry.z
            if px and py and pz then
                local dx = pos.x - px
                local dz = pos.z - pz
                if dx * dx + dz * dz >= ISOLATION_MIN_PEER_DIST_SQ then
                    local ok, onMesh = NavMesh:IsReachable(pos, p or vector.create(px, py, pz))
                    if onMesh == true then
                        if ok == true then
                            return false
                        end
                        confirmedUnreachable += 1
                        if confirmedUnreachable >= ISOLATION_SAMPLE_PEERS then
                            return true
                        end
                    end
                end
            end
        end
    end
    return confirmedUnreachable >= minNeeded
end

-- Bumped on every change of the list (Water.DryGoal's per-bot cache).
BadGoals.version = 0

function BadGoals.Reset()
    list = {}
    BadGoals.version += 1
end

local function sameBadHeight(b, y)
    return math.abs(b.y - y) < NEAR_DY and not (b.belowY and (b.y - y) >= ROOF_BELOW_MIN)
end

local function near(p)
    local now = Clock.now
    local found = nil
    local pruned = false
    for i = #list, 1, -1 do
        local b = list[i]
        if b.untilTime < now then
            table.remove(list, i)
            pruned = true
        elseif not found and (b.x - p.x) ^ 2 + (b.z - p.z) ^ 2 < NEAR_FLAT_SQ and sameBadHeight(b, p.y) then
            found = b
        end
    end
    if pruned then
        BadGoals.version += 1
    end
    return found
end
BadGoals.Near = function(p)
    return near(p) ~= nil
end

-- Returns the observed reachable lower-floor elevation for a bad roof/ledge goal near `p`, or nil.
function BadGoals.BelowY(p)
    local b = near(p)
    return b and b.belowY or nil
end

local function note(goal, belowY)
    local before = #list
    for i = #list, 1, -1 do
        if list[i].untilTime < Clock.now then
            table.remove(list, i)
        end
    end
    if #list ~= before then
        BadGoals.version += 1
    end
    for _, b in ipairs(list) do
        if (b.x - goal.x) ^ 2 + (b.z - goal.z) ^ 2 < NEAR_FLAT_SQ and sameBadHeight(b, goal.y) then
            b.untilTime = Clock.now + KEEP -- (only extended: the cached answers stand - no version bump)
            if belowY and not b.belowY then
                b.belowY = belowY
                BadGoals.version += 1
            end
            return
        end
    end
    if #list < 256 then
        table.insert(list, { x = goal.x, y = goal.y, z = goal.z, untilTime = Clock.now + KEEP, belowY = belowY })
        BadGoals.version += 1
    end
    Stats.Add("badGoals")
end
BadGoals.Note = note -- (Steering: a repeated long stuck within 8 m of the goal)

-- Hooks for a goal that just went on the list from this bot's own path results (Conquest: its flag spot is re-picked).
BadGoals.OnBadGoal = nil

-- A finished path search (state "ready" / "partial" / "failed"). Only goals that stay put go on the list; a moving one
-- (enemy, vehicle, supplier) is remembered per bot for 20 s only (TargetUnreachable).
function BadGoals.OnPathResult(bot, nav, feet, goal, state, waypoints, moving, peers, origGoal)
    local unreachable, why, belowY = false, nil, nil
    if state == "failed" then
        local onMesh = NavMesh:Snap(feet)
        unreachable = onMesh ~= nil and math.abs(onMesh.y - feet.y) <= 1.5 and (onMesh.x - feet.x) ^ 2 + (onMesh.z - feet.z) ^ 2 <= 1
        why = "no path, twice, from the navmesh"
    elseif #waypoints > 0 then
        local finish = waypoints[#waypoints]
        local below = goal.y - finish.y
        unreachable = (goal.x - finish.x) ^ 2 + (goal.z - finish.z) ^ 2 < ROOF_FINISH_FLAT_SQ and below > ROOF_BELOW_MIN
        if unreachable then
            belowY = finish.y
        end
        why = string.format("paths end %.1f m below it, twice", below)
    end
    local last = nav.unreachable
    local lastOrig = nav.unreachableOrig
    local lastMoving = nav.unreachableMoving
    local isMoving = moving == true
    local checkOrig = origGoal or goal
    if isMoving then
        -- (Counted to show the moving-goal rule runs.)
        Stats.Add("movingGoalPathResults")
    end
    if not unreachable then
        nav.unreachable = nil
        nav.unreachableOrig = nil
        nav.unreachableMoving = nil
        return
    end
    if isMoving then
        Stats.Add("movingGoalUnreachable")
    end
    local sameOrigFloor = not lastOrig or math.abs(checkOrig.y - lastOrig.y) <= SAME_FLOOR_DY
    local sameMoving = lastMoving == nil or lastMoving == isMoving
    if last and sameOrigFloor and sameMoving
        and (goal.x - last.x) ^ 2 + (goal.z - last.z) ^ 2 < NEAR_FLAT_SQ
        and math.abs(goal.y - last.y) <= SAME_FLOOR_DY then
        nav.unreachable = nil
        nav.unreachableOrig = nil
        nav.unreachableMoving = nil
        if isMoving then
            Stats.Add("unreachableOtherGoals")
            nav.unreachableOther, nav.unreachableOtherAt = goal, Clock.now
            Log.Limited("unreachable other", string.format("%s: goal [%.1f, %.1f, %.1f] is unreachable - %s - a moving goal (enemy / vehicle / supplier): not chased there for 20 s",
                bot.name, goal.x, goal.y, goal.z, why))
            return
        end
        if state == "failed" and isIsolatedOnMesh(feet, peers) then
            Stats.Add("badGoalIslandPrevented")
            Log.Limited("bad goal island", string.format("%s: isolated navmesh at [%.1f, %.1f, %.1f] - skipped marking [%.1f, %.1f, %.1f] as bad goal",
                bot.name, feet.x, feet.y, feet.z, goal.x, goal.y, goal.z))
            if BadGoals.OnBadGoal then
                BadGoals.OnBadGoal(bot, feet, goal, nil, true)
            end
            return
        end
        Stats.Add("goalsUnreachableByPath")
        note(goal, belowY)
        Log.Limited("bad goal", string.format("%s: goal [%.1f, %.1f, %.1f] is unreachable - %s - marked for 10 minutes", bot.name,
            goal.x, goal.y, goal.z, why))
        if BadGoals.OnBadGoal then
            BadGoals.OnBadGoal(bot, feet, goal, belowY)
        end
    else
        nav.unreachable = goal
        nav.unreachableOrig = checkOrig
        nav.unreachableMoving = isMoving
    end
end

-- True if p is where this bot's paths found a moving goal unreachable in the last 20 s (an enemy on a roof):
-- the bot doesn't chase it there.
function BadGoals.TargetUnreachable(bot, p)
    local nav = bot.nav
    local at = nav and nav.unreachableOther
    if not at or Clock.now - nav.unreachableOtherAt >= 20 then
        return false
    end
    if (p.x - at.x) ^ 2 + (p.z - at.z) ^ 2 < 25 and math.abs(p.y - at.y) < 3 then
        Stats.Add("unreachableTargetTicks")
        return true
    end
    return false
end

return BadGoals
