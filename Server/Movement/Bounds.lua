-- Keeping bots inside their team's combat area (the navmesh runs past the border). Twice a second a bot remembers its
-- last spot inside; a point 8 m ahead that is outside is blocked for paths (5 min); a bot outside walks straight back
-- (the game kills it after TimeToReturn otherwise).

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Steering = require('Steering')
local Water = require('Water')

local Bounds = {}

local CHECK_PERIOD = 0.5
local LOOK_AHEAD = 8.0
local RETURN_DEPTH = 6.0 -- m past the last inside spot a bot outside walks back to
local MOVED_RINGS = { 10, 20, 35, 50, 70, 95, 125, 180 } -- m out the area-moved search looks for a spot inside
local PING_PONG_WINDOW = 15.0 -- s window for consecutive OOB returns to escalate into an area bypass
local AHEAD_BLOCK_WINDOW = 4.0 -- s window for consecutive ahead-OOB blocks to escalate into an area bypass
local AHEAD_BLOCK_COOLDOWN = 2.0 -- s throttle for repeated ahead-OOB marks and repaths at the same spot
local AHEAD_BLOCK_SHIFT_SQ = 3.0 * 3.0 -- m^2 shift in ahead-OOB spot that bypasses same-spot throttle
local BYPASS_ESCALATE_COUNT = 2 -- repeated blocks or returns before requesting an area bypass
local RETURN_CLOSEST_DIST = 40.0 -- m max flat offset for NavMesh:GetClosestReachable return-spot lookup
local RETURN_CLOSEST_DY = 12.0 -- m max vertical offset for NavMesh:GetClosestReachable return-spot lookup
local MAX_RETURN_REACH_CHECKS = 12 -- max IsReachable probes per sector-moved ring scan before GetClosestReachable
-- Coarse-first 16-bearing scan order: cardinals, diagonals, then mid-bearings so MAX_RETURN_REACH_CHECKS covers 360 deg.
local RETURN_RING_ORDER = { 0, 4, 8, 12, 2, 6, 10, 14, 1, 5, 9, 13, 3, 7, 11, 15 }
local VEH_STALL_EXIT_TIME = 4.5 -- s without progress toward safety before bailing out of a land vehicle
local VEH_HARD_EXIT_TIME = 7.5 -- s hard cap outside a normal combat area if still beyond VEH_NEAR_SAFE_DIST
local VEH_MAX_OOB_TIME = 8.5 -- s unconditional hard cap outside a normal combat area before TimeToReturn
local VEH_MOVED_EXIT_TIME = 18.0 -- s cap after a sector shift while actively driving back inside
local VEH_NEAR_SAFE_DIST = 8.0 -- m from return spot where a moving vehicle can finish crossing before TimeToReturn
local VEH_PROGRESS_DIST = 2.0 -- m closer to return spot required to reset vehicle stall clock
local VEH_TURN_MOVE_DIST = 3.0 -- m hull movement allowed while turning around in the first 3 s
local VEH_TURN_GRACE_TIME = 3.0 -- s grace window to turn a tank hull around when first going OOB
local VEH_TURN_OUTWARD_SLACK = 1.0 -- m outward slack allowed for a lateral/turning move during turn grace
local VEH_LEGACY_EXIT_TIME = 5.0 -- s legacy bail threshold for boundsVehicleBailSaved accounting
local DRIVE_AHEAD_REPATH_MIN = 0.75 -- s minimum repath timer when facing an already-cut combat border
local NO_RETURN_RETRY_COOLDOWN = 2.5 -- s backoff between ring scans when > 180 m outside the combat area

local function flatDist(a, b)
    local dx = a.x - b.x
    local dz = a.z - b.z
    return math.sqrt(dx * dx + dz * dz)
end

local function checkReachable(from, to)
    if not NavMesh or NavMesh.IsReachable == nil then
        return true, false
    end
    local ok, onMesh = NavMesh:IsReachable(from, to)
    return ok == true, onMesh == true
end

local function closestReachable(target, from, maxDist, maxDy)
    if not NavMesh or NavMesh.GetClosestReachable == nil then
        return nil
    end
    local cand = NavMesh:GetClosestReachable(target, from)
    if not cand or flatDist(cand, target) > maxDist or math.abs(cand.y - target.y) > maxDy then
        return nil
    end
    return cand
end

local function newState()
    return { timer = 0.0, lastInside = nil, outside = false, areaMoved = false, aheadBlocks = 0, lastAheadBlockAt = -1e9,
        aheadBlockX = nil, aheadBlockZ = nil, aheadBlockUntil = 0.0, noReturnRetryAt = 0.0,
        pingPongCount = 0, lastReturnAt = -1e9, vehProgressAt = nil, vehBestDist = nil, vehMark = nil }
end

function Bounds.Reset(bot)
    bot.bounds = newState()
end

function Bounds.IsOutside(position, teamId)
    return Game:IsOutsideCombatArea(position, teamId)
end

-- Where a route leaves the team's combat area: walking `points` from `from` (the first, points[first]), a sample every
-- `step` m up to `range` m. Returns the first outside spot and the index of the last waypoint before it, or nil.
function Bounds.FirstOutside(points, first, from, teamId, step, range)
    local walked = 0
    for k = first, #points do
        local to = points[k]
        local length = math.sqrt((to.x - from.x) ^ 2 + (to.z - from.z) ^ 2)
        local steps = math.max(1, math.ceil(length / step))
        for s = 1, steps do
            local t = s / steps
            local at = vector.create(from.x + (to.x - from.x) * t, from.y + (to.y - from.y) * t, from.z + (to.z - from.z) * t)
            if Bounds.IsOutside(at, teamId) then
                return at, k - 1
            end
        end
        walked += length
        if walked > range then
            return nil
        end
        from = to
    end
    return nil
end

local BOUNDS_STEER_OPTS = { boundsReturn = true }
local BOUNDS_SWIM_OPTS = { boundsReturn = true, keepView = false }
local DrivingModule = nil

-- True when the bot is on foot outside the combat area with a known return spot.
function Bounds.IsOutsideOnFoot(bot)
    local state = bot and bot.bounds
    if not state or not state.outside or not state.lastInside then
        return false
    end
    if bot.player and bot.player.inVehicle then
        return false
    end
    return true
end

-- Steers an out-of-bounds bot back inside once per tick, preserving combat aim only when actively engaging a visible target.
function Bounds.SteerBack(bot, transform, deltaTime)
    if not Bounds.IsOutsideOnFoot(bot) then
        return false
    end
    local state = bot.bounds
    local engaged = bot.combat ~= nil and bot.combat.targetVisible == true
    local water = bot.steer and bot.steer.water
    local swimmingOut = water ~= nil and ((water.swimTime or 0) >= 1.0 or water.exit ~= nil)
    if not engaged or swimmingOut then
        bot.move.prone = false
        bot.wantCrouch = false
        bot.action.interact = false
    end
    Stats.Add("boundsReturnTicks")
    local back = state.returnTo or state.lastInside
    local steerOpts = (engaged and not swimmingOut) and BOUNDS_STEER_OPTS or BOUNDS_SWIM_OPTS
    Steering.Steer(bot, transform, back, deltaTime, true, false, steerOpts)
    -- With a visible target on dry land the view stays on it, so "forward" would walk at it: project Steering's actual
    -- obstacle-avoided travel direction onto the body's own axes (or stay stopped if Steering held at water/arrival).
    if engaged and not swimmingOut then
        local f, r = transform.forward, transform.right
        local rowF, rowR = math.sqrt(f.x * f.x + f.z * f.z), math.sqrt(r.x * r.x + r.z * r.z)
        local mdx = bot.steer and bot.steer.lastMoveDirX or 0.0
        local mdz = bot.steer and bot.steer.lastMoveDirZ or 0.0
        local md = math.sqrt(mdx * mdx + mdz * mdz)
        if md > 1e-3 and rowF > 1e-3 and rowR > 1e-3 then
            bot.move.forward = (mdx * f.x + mdz * f.z) / (md * rowF)
            bot.move.strafe = -(mdx * r.x + mdz * r.z) / (md * rowR)
            bot.move.sprint = false
            Stats.Add("boundsReturnOnRows")
        elseif md <= 1e-3 then
            bot.move.forward = 0.0
            bot.move.strafe = 0.0
            bot.move.sprint = false
        end
    end
    return true
end

-- Runs the periodic combat-area check (every CHECK_PERIOD) and updates bounds state / ahead blocks / vehicle ejects.
function Bounds.Update(bot, transform, deltaTime, inVehicle)
    local state = bot.bounds
    local feet = transform.trans
    local teamId = bot.player.teamId

    state.timer -= deltaTime
    if state.timer <= 0 then
        state.timer = CHECK_PERIOD
        if not Bounds.IsOutside(feet, teamId) then
            if state.outside then
                Log.Limited("bounds back", string.format("%s back inside the combat area at [%.1f, %.1f]", bot.name, feet.x, feet.z))
                bot.nav.stuck = true -- a fresh path from here
                local recentReturn = Clock.now - (state.lastReturnAt or -1e9) < PING_PONG_WINDOW
                state.pingPongCount = recentReturn and ((state.pingPongCount or 0) + 1) or 1
                state.lastReturnAt = Clock.now
                -- (Not from a vehicle: the request would wait for the next walk on foot with a stale cut point.)
                if state.pingPongCount >= BYPASS_ESCALATE_COUNT and bot.nav and not bot.player.inVehicle then
                    bot.nav.areaBypassWanted = true
                    bot.nav.areaCutAt = state.outsideAt or feet
                end
            end
            state.outside = false
            state.areaMoved = false
            state.noReturnRetryAt = 0.0
            state.vehProgressAt = nil
            state.vehBestDist = nil
            state.vehMark = nil
            state.lastInside, state.returnTo = feet, nil
            -- Look ahead along the body's facing: the way on leaves the area there.
            local forward = transform.forward
            local length = math.sqrt(forward.x ^ 2 + forward.z ^ 2)
            if length > 1e-3 then
                local ahead = feet + vector.create(forward.x / length * LOOK_AHEAD, 0, forward.z / length * LOOK_AHEAD)
                if Bounds.IsOutside(ahead, teamId) then
                    local now = Clock.now
                    local sameAheadSpot = state.aheadBlockX ~= nil
                        and ((ahead.x - state.aheadBlockX) ^ 2 + (ahead.z - state.aheadBlockZ) ^ 2) <= AHEAD_BLOCK_SHIFT_SQ
                        and now < (state.aheadBlockUntil or 0.0)
                    if not sameAheadSpot then
                        state.aheadBlockX = ahead.x
                        state.aheadBlockZ = ahead.z
                        state.aheadBlockUntil = now + AHEAD_BLOCK_COOLDOWN
                        NavMesh:MarkBlocked(ahead, 6.0, 300)
                        bot.nav.stuck = true
                        if bot.drive then
                            local minWait = bot.drive.areaCut and DRIVE_AHEAD_REPATH_MIN or 0.0
                            if (bot.drive.repathTimer or 0) > minWait then
                                bot.drive.repathTimer = minWait
                            end
                        end
                        Stats.Add("boundsAheadBlocks")
                    end
                    local navGoal = bot.nav and bot.nav.goal or nil
                    local holdingFire = bot.combat and bot.combat.targetVisible == true
                        and math.abs(bot.move and bot.move.forward or 0.0) <= 0.1
                    if navGoal and not bot.player.inVehicle and not bot.nav.areaBypass and not holdingFire
                        and not Bounds.IsOutside(navGoal, teamId)
                        and ((navGoal.x - feet.x) * forward.x + (navGoal.z - feet.z) * forward.z) > 0 then
                        local recentBlock = now - (state.lastAheadBlockAt or -1e9) < AHEAD_BLOCK_WINDOW
                        state.aheadBlocks = recentBlock and ((state.aheadBlocks or 0) + 1) or 1
                        state.lastAheadBlockAt = now
                        if state.aheadBlocks >= BYPASS_ESCALATE_COUNT then
                            bot.nav.areaBypassWanted = true
                            bot.nav.areaCutAt = ahead
                        end
                    end
                else
                    state.aheadBlocks = 0
                    state.aheadBlockX = nil
                    state.aheadBlockZ = nil
                    state.aheadBlockUntil = 0.0
                end
            end
        elseif state.lastInside ~= nil
            or (inVehicle ~= "air" and not (inVehicle == true and not Water.OnLand(feet))
                and Clock.now >= (state.noReturnRetryAt or 0.0)) then
            -- Outside the combat area (including OOB aircraft/boat bailout where lastInside is nil, or a fallen sector).
            local hadLastInside = state.lastInside ~= nil
            if not hadLastInside or Bounds.IsOutside(state.lastInside, teamId) then
                -- Walk/drive to the nearest reachable spot inside the area as it is now (MOVED_RINGS); none: follow the goal.
                -- (The goal alone can be too far to reach before TimeToReturn.)
                local inside, unknownInside, fallbackInside = nil, nil, nil
                local hasReachApi = NavMesh ~= nil and NavMesh.IsReachable ~= nil
                local reachChecks = 0
                for _, r in ipairs(MOVED_RINGS) do
                    for oi = 1, #RETURN_RING_ORDER do
                        local k = RETURN_RING_ORDER[oi]
                        local a = k * math.pi / 8
                        local p = vector.create(feet.x + math.cos(a) * r, feet.y, feet.z + math.sin(a) * r)
                        if not Bounds.IsOutside(p, teamId) then
                            if not hasReachApi then
                                inside = p
                                break
                            elseif reachChecks < MAX_RETURN_REACH_CHECKS then
                                reachChecks += 1
                                local ok, onMesh = checkReachable(feet, p)
                                if onMesh and ok then
                                    inside = p
                                    break
                                elseif not onMesh and not unknownInside then
                                    unknownInside = p
                                elseif not fallbackInside then
                                    fallbackInside = p
                                end
                            else
                                if not fallbackInside then
                                    fallbackInside = p
                                end
                                break
                            end
                        end
                    end
                    if inside or reachChecks >= MAX_RETURN_REACH_CHECKS then
                        break
                    end
                end
                if not inside then
                    local seed = unknownInside or fallbackInside
                    if seed then
                        local closest = closestReachable(seed, feet, RETURN_CLOSEST_DIST, RETURN_CLOSEST_DY)
                        if closest and not Bounds.IsOutside(closest, teamId) then
                            inside = closest
                            Stats.Add("boundsReachableReturn")
                        else
                            inside = seed
                        end
                    end
                end
                if inside then
                    if not state.outside and (not state.outsideSince or Clock.now - (state.lastOutsideAt or 0) > 10) then
                        state.outsideSince, state.outsideAt = Clock.now, feet
                    else
                        state.outsideSince = state.outsideSince or Clock.now
                        state.outsideAt = state.outsideAt or feet
                    end
                    state.lastOutsideAt = Clock.now
                    state.lastInside, state.returnTo = inside, inside
                    state.outside = true
                    state.areaMoved = true
                    state.noReturnRetryAt = 0.0
                    if inVehicle == true and Water.OnLand(feet) then
                        state.vehProgressAt = Clock.now
                        state.vehBestDist = flatDist(feet, inside)
                        state.vehMark = feet
                    else
                        state.vehProgressAt = nil
                        state.vehBestDist = nil
                        state.vehMark = nil
                    end
                    Stats.Add("boundsMovedBackIn")
                    Log.Limited("bounds moved", string.format("%s outside the combat area at [%.1f, %.1f] and its last inside spot is outside too (the area moved) - back to the nearest inside spot [%.1f, %.1f], %.0f m",
                        bot.name, feet.x, feet.z, inside.x, inside.z, math.sqrt((inside.x - feet.x) ^ 2 + (inside.z - feet.z) ^ 2)))
                    bot.nav.stuck = true
                else
                    Log.Limited("bounds moved", string.format("%s outside the combat area at [%.1f, %.1f] and its last inside spot is outside too (the area moved), nothing inside within %.0f m - following its goal",
                        bot.name, feet.x, feet.z, MOVED_RINGS[#MOVED_RINGS]))
                    state.lastInside = nil
                    state.outside = false
                    state.areaMoved = false
                    state.noReturnRetryAt = Clock.now + NO_RETURN_RETRY_COOLDOWN
                    state.vehProgressAt = nil
                    state.vehBestDist = nil
                    state.vehMark = nil
                    if hadLastInside then
                        bot.nav.stuck = true
                    end
                end
            else
                -- In a land vehicle outside the combat area: keep healthy, actively returning tanks inside the hull
                -- instead of kicking crews out at 5 s; bail only when stalled without progress or past the safety cap.
                if inVehicle == true and Water.OnLand(feet) and state.outside and state.outsideSince then
                    local back = state.returnTo or state.lastInside
                    local distBack = back and flatDist(feet, back) or math.huge
                    if not state.vehProgressAt then
                        state.vehProgressAt = Clock.now
                        state.vehBestDist = distBack
                        state.vehMark = feet
                    else
                        local inTurnGrace = (Clock.now - state.outsideSince) <= VEH_TURN_GRACE_TIME
                        if inTurnGrace and distBack > (state.vehBestDist or 0.0) then
                            -- Track the farthest outward overshoot during initial braking/turning without resetting the stall clock;
                            -- only a lateral/inward turn maneuver (not accelerating deeper OOB) resets vehProgressAt below.
                            state.vehBestDist = distBack
                        end
                        local markDist = (back and state.vehMark) and flatDist(state.vehMark, back) or math.huge
                        if distBack <= (state.vehBestDist or math.huge) - VEH_PROGRESS_DIST then
                            state.vehBestDist = distBack
                            state.vehProgressAt = Clock.now
                            state.vehMark = feet
                        elseif inTurnGrace and state.vehMark
                            and flatDist(feet, state.vehMark) >= VEH_TURN_MOVE_DIST
                            and distBack <= markDist + VEH_TURN_OUTWARD_SLACK then
                            state.vehBestDist = math.max(state.vehBestDist or 0.0, distBack)
                            state.vehProgressAt = Clock.now
                            state.vehMark = feet
                        end
                    end
                    local outFor = Clock.now - state.outsideSince
                    local stalledFor = Clock.now - state.vehProgressAt
                    local movingIn = stalledFor <= VEH_STALL_EXIT_TIME
                    local shouldBail = (not movingIn)
                        or (state.areaMoved and outFor > VEH_MOVED_EXIT_TIME)
                        or (not state.areaMoved and outFor > VEH_MAX_OOB_TIME)
                        or (not state.areaMoved and outFor > VEH_HARD_EXIT_TIME and distBack > VEH_NEAR_SAFE_DIST)
                    if shouldBail then
                        Stats.Add("boundsVehicleExits")
                        Log.Limited("bounds vehicle exit", string.format("%s's vehicle stuck outside the combat area at [%.1f, %.1f] for %.0f s - getting out to walk back",
                            bot.name, feet.x, feet.z, outFor))
                        bot.player:ExitVehicle(true)
                        if not DrivingModule then
                            DrivingModule = require('Driving')
                        end
                        if DrivingModule and DrivingModule.Forget then
                            DrivingModule.Forget(bot)
                        end
                        state.outsideSince = Clock.now
                        state.vehProgressAt = nil
                        state.vehBestDist = nil
                        state.vehMark = nil
                    elseif outFor > VEH_LEGACY_EXIT_TIME then
                        Stats.Add("boundsVehicleBailSaved")
                    end
                elseif state.vehProgressAt then
                    state.vehProgressAt = nil
                    state.vehBestDist = nil
                    state.vehMark = nil
                end
                -- (Out again within 10 s keeps the first exit's clock and spot: the game's timer doesn't reset either.)
                if not state.outside and (not state.outsideSince or Clock.now - (state.lastOutsideAt or 0) > 10) then
                    state.outsideSince, state.outsideAt = Clock.now, feet
                end
                state.lastOutsideAt = Clock.now
                if not state.outside then
                    -- Aim RETURN_DEPTH m past the last inside spot (if inside): that spot sits right at the border, and
                    -- bots heading for it drifted along the line and stayed out.
                    local dx, dz = state.lastInside.x - feet.x, state.lastInside.z - feet.z
                    local d = math.sqrt(dx * dx + dz * dz)
                    state.returnTo = nil
                    if d > 0.1 then
                        local deeper = vector.create(state.lastInside.x + dx / d * RETURN_DEPTH, state.lastInside.y,
                            state.lastInside.z + dz / d * RETURN_DEPTH)
                        if not Bounds.IsOutside(deeper, teamId) then
                            state.returnTo = deeper
                        end
                    end
                    local back = state.returnTo or state.lastInside
                    if inVehicle == true and Water.OnLand(feet) then
                        state.vehProgressAt = Clock.now
                        state.vehBestDist = back and flatDist(feet, back) or math.huge
                        state.vehMark = feet
                    else
                        state.vehProgressAt = nil
                        state.vehBestDist = nil
                        state.vehMark = nil
                    end
                    Log.Limited("bounds left", string.format("%s left the combat area at [%.1f, %.1f] - heading back to [%.1f, %.1f]",
                        bot.name, feet.x, feet.z, back.x, back.z))
                    NavMesh:MarkBlocked(feet, 8.0, 300)
                    if bot.drive then
                        bot.drive.repathTimer = 0.0
                    end
                    Stats.Add("boundsLeft")
                end
                state.outside = true
            end
        end
    end

end

return Bounds
