-- Aims the view at an enemy: lead from its measured velocity, hold-over for bullet drop from the gun's own ballistics,
-- a small human aim error that drifts to each new draw, and a damped closed-loop turn on the body's real forward.

local Clock = require('../Clock')
local Perception = require('Perception')

local Aiming = {}

Aiming.TURN_RATE = 4.0       -- radians per second the view may turn (closed loop on the body forward)
Aiming.PITCH_SIGN = 1.0      -- +1 = positive pitch looks up (desired pitch = atan2(dy, horizontal))
Aiming.ADS_RANGE = 4.0       -- past this a bot aims down sights; inside it, point-blank, it hip-fires
Aiming.AIM_ERROR_SIGMA = 0.015 -- radians of per-scan aim error

local SHOT_ERROR_SCALE = 0.45 -- scales DrawShotError so initial 3x spread aligns with AIM_ERROR_SIGMA
local BURST_SPREAD_PER_SHOT = 0.14 -- per-round automatic burst growth
local TWO_PI = 2 * math.pi

function Aiming.Wrap(angle)
    angle = math.fmod(angle, TWO_PI)
    return angle < 0 and angle + TWO_PI or angle
end

-- A normal draw (Box-Muller).
function Aiming.Normal(sigma)
    local u1 = math.max(math.random(), 1e-6)
    local u2 = math.random()
    return sigma * math.sqrt(-2 * math.log(u1)) * math.cos(TWO_PI * u2)
end

-- Turns the view toward the world point `point` at the turn rate, plain (no damping): the last-seen watch.
-- Returns the facing cosine of the body toward it and the flat distance, or nil when it is right here.
function Aiming.Watch(bot, me, point, deltaTime)
    local steer = bot.steer
    local feet = me.feet
    local lx, lz = point.x - feet.x, point.z - feet.z
    local lh = math.sqrt(lx * lx + lz * lz)
    if lh <= 1 then
        return nil, lh
    end
    -- (A spot, not a soldier: aimed at standing chest height.)
    local ldy = (point.y + Perception.ChestHeight(0)) - (feet.y + me.eyeHeight)
    local facing = (me.fwdX * lx + me.fwdZ * lz) / lh
    local cross = (me.fwdX * lz - me.fwdZ * lx) / lh
    local combat = bot.combat
    local rearMult = (combat and (combat.rearSearchUntil or 0.0) > Clock.now) and (combat.rearTurnMult or 0.72) or 1.0
    local step = Aiming.TURN_RATE * rearMult * deltaTime
    steer.viewYaw = Aiming.Wrap(steer.viewYaw + math.clamp(math.atan2(cross, facing), -step, step))
    steer.viewPitch += math.clamp(Aiming.PITCH_SIGN * math.atan2(ldy, lh) - steer.viewPitch, -step, step)
    return facing, lh
end

-- Aims the view at target (a snapshot entry) for this tick. Returns the aim: { distance (to the led aim point),
-- horizontal, dx, dy, dz (eye to aim point), yawError, commandedPitch }, or nil when the target is right on top of it.
function Aiming.Aim(bot, combat, me, target, deltaTime)
    local steer = bot.steer
    local feet, position = me.feet, target.position
    local dx, dz = position.x - feet.x, position.z - feet.z
    -- Chest height by the target's live pose; its head when only the head shows over cover.
    local aimHeight = (combat.aimHead and combat.targetId == target.id) and Perception.EyeHeight(target.pose)
        or Perception.ChestHeight(target.pose)
    local dy = (position.y + aimHeight) - (feet.y + me.eyeHeight)
    local horizontal = math.sqrt(dx * dx + dz * dz)
    if horizontal < 1e-3 then
        return nil
    end
    -- Lead a moving target by the flight time and hold over for the drop (the gun's muzzle speed and gravity).
    local engaged = combat.engagedId == target.id
    if engaged then
        local flight = math.sqrt(horizontal * horizontal + dy * dy) / math.max(combat.bulletSpeed, 100)
        dx += combat.targetVelX * flight
        dz += combat.targetVelZ * flight
        dy += 0.5 * combat.bulletGravity * flight * flight
        horizontal = math.max(math.sqrt(dx * dx + dz * dz), 1e-3)
    end

    -- The aim error drifts to each new draw over ~0.17 s; snapping to it made the view shake with automatics.
    local ease = math.min(1, deltaTime * 6)
    combat.aimErrorYaw += (combat.aimErrorTargetYaw - combat.aimErrorYaw) * ease
    combat.aimErrorPitch += (combat.aimErrorTargetPitch - combat.aimErrorPitch) * ease

    -- Closed loop on the live body forward against the target direction; positive cross(forward, dir) raises view yaw.
    local dirX, dirZ = dx / horizontal, dz / horizontal
    local facing = me.fwdX * dirX + me.fwdZ * dirZ
    local cross = me.fwdX * dirZ - me.fwdZ * dirX
    local yawError = math.atan2(cross, facing) + combat.aimErrorYaw
    -- Plus the learned pitch trim (the gun sits above the commanded aim) once sights are up, past ADS_RANGE.
    local distance = math.sqrt(horizontal * horizontal + dy * dy)
    local trim = distance > Aiming.ADS_RANGE and (combat.pitchTrim or 0) or 0
    local commandedPitch = math.clamp(Aiming.PITCH_SIGN * math.atan2(dy, horizontal) + combat.aimErrorPitch + trim, -1.4, 1.4)
    combat.aimPoint = vector.create(feet.x + dx, feet.y + me.eyeHeight + dy, feet.z + dz)
    local step = Aiming.TURN_RATE * deltaTime
    -- Damped (80 ms time constant; the full error per tick overshoots since the body trails a tick), plus the target's
    -- bearing rate as feed-forward so a mover isn't trailed. Capped at the turn rate.
    local gain = 1 - math.exp(-deltaTime / 0.08)
    local bearingRate = engaged and (dirX * combat.targetVelZ - dirZ * combat.targetVelX) / math.max(horizontal, 1) or 0
    local yawStep = (math.abs(yawError) > step and yawError or yawError * gain) + bearingRate * deltaTime
    steer.viewYaw = Aiming.Wrap(steer.viewYaw + math.clamp(yawStep, -step, step))
    local pitchDelta = commandedPitch - steer.viewPitch
    steer.viewPitch += math.clamp(math.abs(pitchDelta) > step and pitchDelta or pitchDelta * math.max(gain, 0.5), -step, step)

    return {
        distance = distance,
        horizontal = horizontal,
        dx = dx,
        dy = dy,
        dz = dz,
        yawError = yawError,
        commandedPitch = commandedPitch,
    }
end

-- Fire only once the aim is within about the target's size (half a torso's width, half a chest's height).
function Aiming.OnTarget(bot, aim)
    local range = math.max(aim.distance, 1)
    local yawTolerance = math.clamp(math.atan2(0.35, range), 0.012, 0.06)
    local pitchTolerance = math.clamp(math.atan2(0.45, range), 0.015, 0.07)
    return math.abs(aim.yawError) < yawTolerance and math.abs(bot.steer.viewPitch - aim.commandedPitch) < pitchTolerance
end

-- Draws a new human aim error (radians; the engine adds gun spread). Settles 3x->1x over ~0.6 s, grows with burst,
-- movement and suppression, smaller crouched/prone; x1 up to 30 m, x0.55 from 70 m. Returns the sigma used.
function Aiming.DrawShotError(combat, automatic, distance)
    local base = automatic and 0.009 or 0.007
    local burstStep = combat.burstShotsLeft > 0 and math.max(0, combat.burstShotIndex - 1) or 0
    local sigma = base
        * (1 + 2 * math.exp(-combat.settleTime / 0.6))
        * (1 + (automatic and BURST_SPREAD_PER_SHOT * burstStep or 0))
        * (combat.movedLastTick and 1.6 or 1)
        * (1 + math.min(combat.targetSpeed, 8) * 0.08)
        * (combat.proneHold > 0 and 0.7 or combat.crouchHold > 0 and 0.85 or 1)
        * (1 + combat.suppression)
    local rangeSteady = 1 - 0.45 * math.clamp((distance - 30) / 40, 0, 1)
    local scaled = sigma * SHOT_ERROR_SCALE * rangeSteady
    combat.aimErrorTargetYaw = Aiming.Normal(scaled)
    combat.aimErrorTargetPitch = Aiming.Normal(scaled)
    return scaled
end

return Aiming
