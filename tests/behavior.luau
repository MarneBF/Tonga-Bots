-- run_behavior.py embeds the actual plugin sources. Only the host and unrelated systems are stubs.
math.randomseed(2026)
local function noop() end
local function no() return false end
local function yes() return true end
local disk, chat, output
local file = {
	Read = function() return disk end,
	Write = function(_, name, data) assert(name == "settings.txt") disk = data end,
	Delete = function(_, name) assert(name == "settings.txt") disk = nil end,
}
local flags, vehicles, destination = {}, {}, nil
local mates = {}
local clock = { now = 100 }
local function boot(oldConfig)
	local modules = {
		Clock = clock, Log = { Notice = noop, Limited = noop, Warn = noop }, Stats = { Add = noop },
		Report = {}, Reinforcements = {}, Vehicles = { List = function() return vehicles end }, Airborne = {}, Mcoms = {}, Doors = {},
		GameMode = { HasPlantObjectives = no, IsAirborne = no },
		BadGoals = { Near = no, TargetUnreachable = no, version = 1 },
		Steering = { EnsureView = function() return 1, 0 end }, Routes = {}, Melee = {}, ShotTracer = {},
		TankGun = { IsCannonEmplacement = no }, VehicleTraps = { SetSkipCheck = noop }, VehicleRepair = {}, Flying = {}, Perf = {},
		Outpost = {}, Fortify = {}, FinalStand = {}, Sectors = {},
		Water = { IsDeep = no, IsWaterAt = no, InWater = no }, Bounds = { IsOutside = no },
		Build = {}, BotSpawner = {}, Grenades = { CanAntiTank = no }, ArmourHits = {},
		Navigator = {
			NearestMeshAtLevel = function(p) return p end,
			NavigateTo = function(_, _, pos) destination = pos end,
		},
		Governor = { ScanInterval = function() return 0.25 end, LosChecks = function() return 4 end },
		Points = {
			Radius = function() return 15 end,
			List = function() return flags end, IsCapturable = yes, IsBase = no, IsInside = no,
			Secured = function(point, team) return point.team == team end, RecentlyLost = no,
		},
	}
	local host = setmetatable({
		File = file, Events = { Subscribe = function(_, name, fn) assert(name == "Player:Chat") chat = fn end },
		RaycastManager = { Raycast = noop }, PlayerManager = { GetPlayersBySquad = function() return mates end },
		NavMesh = { Snap = function(_, p) return p end },
		Game = { IsOutsideCombatArea = no, GetMapName = noop, GetGameMode = noop },
		CharacterPoseType = { CharacterPoseType_Crouch = 1, CharacterPoseType_Prone = 2 },
		RayCastFlags = setmetatable({}, { __index = function() return 0 end }),
	}, { __index = getfenv() })
	function host.require(path)
		local name = path:match("([^/]+)$")
		if not modules[name] then
			local chunk = assert(loadstring(assert(sources[name], path), name))
			modules[name] = setfenv(chunk, host)()
		end
		return modules[name]
	end
	if oldConfig then
		local config = host.require("Config")
		config.BattleAttraction, config.AttackPressure = nil, nil
		config.RespawnDelay = 3
	end
	host.require("Commands").Install({ ApplyAutoBotCount = noop })
	return host.require
end

local function send(text, name)
	output = {}
	local player = { name = name or "Admin", SendMessage = function(_, msg) table.insert(output, msg) end }
	assert(chat(player, nil, "!BoTs " .. text) == false)
	assert(#output > 0, text)
	return table.concat(output, " ")
end
local function set(key, value, scope)
	local msg = send("behavior set " .. (scope or "team1") .. " " .. key .. " " .. value)
	assert(msg:find(" = "), msg)
end
local legacy = boot(true)("Behavior")
assert(legacy.For(1).battle == 0 and legacy.For(2).attack == 0 and legacy.For(1).respawn == 3)
assert(send("behavior help"):find("battle"))
set("battle", 90, "global")
set("battle", 0, "team1")
set("battle", 100, "team2")
send("behavior reset global battle")
assert(legacy.Value(0, "BattleAttraction") == 50 and legacy.For(1).battle == -1 and legacy.For(2).battle == 1)
send("behavior reset team1")
assert(legacy.For(1).battle == 0 and legacy.For(2).battle == 1)
send("behavior reset all battle")
assert(legacy.For(2).battle == 0 and disk == nil)
print("PASS: upgrade with existing Config.lua and scoped resets")

local loadModule = boot()
local behavior = loadModule("Behavior")
local aliases = { "attack", "battle", "range", "flank", "defense", "focus", "squad", "awareness",
	"reaction", "aim", "cover", "revive", "supply", "engineer", "antitank", "vehicle" }
assert(#behavior.Keys == 20)
for i, alias in ipairs(aliases) do
	local key = behavior.Keys[i]
	assert(behavior.Key(alias) == key and behavior.Value(1, key) == 50)
	for _, v in ipairs({0, 50, 100}) do
		set(alias, v)
		assert(behavior.For(1)[alias] == (v - 50) / 50 and behavior.For(2)[alias] == 0, alias)
	end
end
send("behavior reset all")
assert(disk == nil)
set("BATTLE", 90, "1")
set("battle", 25, "global")
set("RespawnDelay", 2.5, "2")
set("giveup", 0)
set("spawn", 1)
set("order", "STOP")
local config = loadModule("Config")
config.Admins = { "ADMIN" }
local before = disk
assert(send("behavior get all battle", "guest"):find("BattleAttraction%*=90"))
assert(send("behavior settings team2", "guest"):find("RespawnDelay%*=2.5"))
for _, cmd in ipairs({ "behavior set all battle 10", "behavior reset team1", "set BattleAttraction 10", "reset all" }) do
	assert(send(cmd, "guest"):find("admins"))
end
for _, args in ipairs({ "team1 battle -1", "1 battle 101", "global aim 3.5", "2 aim nan", "2 aim",
	"all aim 123abc", "all order freeze", "1 spawn 1.1", "1 respawn -1", "1 giveup 1e999",
	"1 AutoBotCount 0", "3 attack 75", "1 unknown 3" }) do
	assert(not send("behavior set " .. args):find(" = "), args)
end
assert(disk == before)
disk ..= "team2.AttackPressure 101\nteam1.UnknownKey 33\n"
loadModule = boot()
behavior = loadModule("Behavior")
local t1, t2 = behavior.For(1), behavior.For(2)
assert(t1.battle == 0.8 and t2.battle == -0.5 and t2.attack == 0)
assert(t1.giveup == 0 and t1.spawn == 1 and t1.order == "stop" and t2.respawn == 2.5)
send("set BattleAttraction 60")
assert(behavior.For(1).battle == 0.8 and behavior.For(2).battle == 0.2)
send("behavior reset 1 battle")
assert(behavior.For(1).battle == 0.2)
set("order", "roam", "all")
assert(behavior.For(1).order == "roam" and not behavior.Override(1, "DefaultOrder"))
send("set MaxBots 30")
send("behavior reset all")
assert(loadModule("Config").MaxBots == 30 and behavior.For(2).respawn == 1)
set("range", 0)
send("reset all")
assert(disk == nil and behavior.For(1).range == 0)
print("PASS: 20 settings, validation, permissions, inheritance, persistence and legacy commands")

local origin, front = vector.create(0, 0, 0), vector.create(100, 0, 0)
local perception, director = loadModule("Perception"), loadModule("Director")
flags = { { key = "A", name = "A", position = front, team = 2, maxCapture = 4 },
	{ key = "B", name = "B", position = -front, team = 2, maxCapture = 4 } }
local bots, alive = {}, {}
for id = 1, 12 do
	bots[id] = { name = "bot", player = { id = id, teamId = 1, squadId = 2 }, objective = { directorRole = 0 } }
	alive[id] = { id = id, position = origin }
end
for id = 21, 24 do
	perception.NoteSpotted(1, { id = id, position = front, fwdX = -1 })
end
local function atA()
	director.Update(bots, 10, alive)
	local n = 0
	for _, bot in ipairs(bots) do
		assert(bot.objective.directorKey)
		if bot.objective.directorKey == "A" then n += 1 end
	end
	return n
end
assert(atA() == 6 and perception.Hotspot(1) == front and not perception.Hotspot(2))
set("battle", 100)
local battle = atA()
set("battle", 50)
set("flank", 100)
local flank = atA()
set("battle", 100)
local both = atA()
assert(battle > 6 and battle < 12 and flank < 6 and both > 6)
print("PASS: bots at busy flag out of 12, normal/battle/flank/both", 6, battle, flank, both)
local _, fx, fz = perception.Contact(1, front)
local nav = loadModule("LocalNav")
local rear = nav.PickOnlineFlank(bots[1], origin, front, 1, 90, false, fx, fz)
assert(rear and rear.x > front.x and math.abs(rear.z) > 8)
local conquest = loadModule("Conquest")
local unit = bots[1]
local flag = conquest.NewState()
unit.objective.flag = flag
flag.key, flag.goalFor, flag.goal = "A", "A", front
local function move(feet)
	destination = nil
	conquest.Move(unit, { trans = feet }, flags[1], 0.1, { insideByTeam = {} })
	return destination
end
local waypoint = move(origin)
assert(waypoint and waypoint.x > front.x and flag.flankActive)
assert(move(waypoint * 0.78) == waypoint, "must not turn back early on a rear approach")
assert(move(waypoint) == front and not flag.flankActive)
set("flank", 0)
assert(move(origin) == front)
set("flank", 100)
clock.now += 13
assert(not perception.Hotspot(1) and atA() == 6)
perception.ResetLast()
local hotspot = vector.create(50, 0, 35)
perception.NoteSpotted(1, { id = 21, position = hotspot })
perception.NoteSpotted(1, { id = 22, position = hotspot })
set("flank", 0)
assert(move(origin) == hotspot and move(hotspot) == front)
clock.now += 3.1
set("focus", 100)
assert(move(origin) == front)
send("behavior reset all")
print("PASS: battle detour, return to original objective and focus")
flags[1].team = 1
local guards = atA()
set("attack", 100)
assert(atA() < guards)
set("attack", 50)
set("defense", 100)
assert(atA() > guards)
send("behavior reset all")
print("PASS: rear waypoint, contact expiry and defense allocation")

local weapon, aiming, targeting = loadModule("Weapon"), loadModule("Aiming"), loadModule("Targeting")
local gun = { gunAutomatic = true, falloffEnd = 40, burstShotsLeft = 2, burstShotIndex = 3,
	settleTime = 1, targetSpeed = 0, proneHold = 0, crouchHold = 0, suppression = 0 }
perception.IsShotBlocked = no
local function sees(pos)
	local combat = { attackerTimer = 0, suppression = 0, lastSeenTimer = 0 }
	local me = { id = 1, team = 1, feet = origin, eye = origin, fwdX = 1, fwdZ = 0 }
	local enemy = { id = 21, team = 2, player = { name = "enemy" }, position = pos, fwdX = -1, fwdZ = 0 }
	targeting.Update(bots[1], combat, 3, {enemy}, me, front)
	return combat.targetVisible
end
assert(weapon.HoldFireRange(gun, behavior.For(1)) == 80 and not sees(front * 1.2))
set("range", 100)
assert(weapon.HoldFireRange(gun, behavior.For(1)) > 120 and sees(front * 1.2))
set("range", 0)
assert(not sees(front * 0.6))
local side = vector.create(5, 0, 30)
assert(not sees(side))
set("awareness", 100)
assert(sees(side))
local spread = aiming.DrawShotError(gun, true, 40, behavior.For(1))
set("aim", 100)
assert(aiming.DrawShotError(gun, true, 40, behavior.For(1)) < spread)
print("PASS: target acquisition, weapon range, peripheral vision and shot spread")

local revive = loadModule("Revive")
local medic = bots[1]
medic.kitClass, medic.Soldier = "Medic", yes
perception.Downed = function()
	return { { id = 99, team = 1, position = front * 0.75,
		player = { name = "patient", isValid = true, onlineId = 0, squadId = 3 } } }
end
revive.Assign({medic}, alive, 1)
assert(not medic.revive)
set("revive", 100)
revive.Assign({medic}, alive, 1)
assert(medic.revive and medic.revive.id == 99)
local soldier = { isValid = true, weaponsComponent = { weapons = { {primaryAmmo = 30} } } }
local ammo = { ammoCheckTimer = 0, primaryRoundsMax = 100 }
weapon.CheckAmmo(medic, ammo, soldier, 4)
assert(not ammo.lowAmmo)
set("supply", 100)
weapon.CheckAmmo(medic, ammo, soldier, 4)
assert(ammo.lowAmmo)
print("PASS: medic dispatch and low-ammo threshold")

local supplies = loadModule("Supplies")
local giver = { name = "giver", player = { id = 4, teamId = 1 }, action = {}, move = {}, combat = { suppression = 0 },
	steer = { viewPitch = 0, viewYaw = 0 }, loadoutNames = { [2] = "Medical_Pouch" } }
local patient = { id = 7, team = 1, health = 80, maxHealth = 100, position = vector.create(10, 0, 0),
	player = { isValid = true, onlineId = 0, name = "patient", soldier = soldier }, soldier = soldier }
local pouch = { isValid = true, CanSupply = yes, weaponsComponent = { weapons = { [3] = { primaryAmmo = 2 } } } }
local function offer(value)
	set("supply", value)
	supplies.Reset(giver)
	giver.supplies.considerTimer = 0
	return supplies.Update(giver, pouch, { trans = origin }, { patient }, false, 0.1)
end
assert(not offer(50) and offer(100) and giver.supplies.targetId == 7)
print("PASS: proactive medical supply to a teammate")


local repair = loadModule("RepairVehicles")
local truck = { id = 53, crewTeam = 1, armour = true, position = vector.create(40, 0, 0),
	entity = { isValid = true, health = 92, maxHealth = 100 } }
vehicles = { truck }
local support = { player = { id = 10, teamId = 1, squadId = 0 }, Soldier = function() return soldier end,
	name = "support", kitClass = "Support", objective = {} }
assert(not repair.Move(support, { trans = origin }, 0.2))
set("engineer", 100)
clock.now += 1
assert(repair.Move(support, { trans = origin }, 0.2))
assert(support.objective.why == "repair friendly vehicle")
local at = loadModule("AntiTank")
local assault = { player = { id = 11, teamId = 1, squadId = 2 }, name = "assault",
	loadoutNames = { [2] = "PIAT" }, antiTank = at.NewState() }
local launcher = { isValid = true, weaponsComponent = { weapons = { [3] = { primaryAmmo = 2 } } } }
local function hunt()
	return at.Update(assault, launcher, {}, { feet = origin }, 0.5)
end
truck.crewTeam, truck.position = 2, front * 1.4
perception.IsSightBlocked = no
assert(not hunt())
set("antitank", 100)
local mode, target = hunt()
assert(mode == "navigate" and target == truck.position)
print("PASS: Support vehicle repair and anti-armour pursuit")

send("behavior reset all")
local driving = loadModule("Driving")
local driver = { player = { id = 3, teamId = 1 }, name = "driver", wantsVehicle = true }
truck.type, truck.crewTeam, truck.position = "test/VEH_Tank_A", 0, front * 0.50
truck.entity.acceptsPlayers, truck.entity.GetPlayerInEntry = true, noop
assert(not driving.Consider(driver, origin, front))
set("vehicle", 100)
driver.driveCheck, driver.wantsVehicle = 0, true
assert(driving.Consider(driver, origin, front) and driver.drive.vehicleId == truck.id)

local rush, squad = loadModule("Rush"), loadModule("SquadLead")
local follower = { player = { id = 13, teamId = 1, squadId = 2 }, name = "follower", objective = { rush = rush.NewState() } }
follower.objective.rush.aggressionRoll = 0.7
assert(not rush.IsAggressiveAttacker(follower))
set("attack", 100)
assert(rush.IsAggressiveAttacker(follower))
mates = { { isSquadLeader = true, teamId = 1, squadId = 2, onlineId = 1, isValid = true,
	name = "leader", soldier = { isAlive = true, worldTransform = { trans = front * 0.4 } } } }
assert(squad.Think(follower) and not follower.objective.squadLeadFlag)
set("squad", 100)
assert(not squad.Think(follower) and follower.objective.squadLeadFlag == "A")
print("PASS: vehicle selection, Rush aggression and human squad leader support")

local firing = loadModule("Firing")
local function engage(value, temperament, pace)
	set("reaction", value)
	set("cover", value)
	math.randomseed(1234)
	local covers, delay = 0, 0
	for _ = 1, 50 do
		local combat = { suppression = 0, proneHold = 0, crouchHold = 0, temperament = temperament, pace = pace }
		local bot = { name = "test", player = {teamId = 1}, cover = {} }
		local enemy = { id = 55, player = {name = "enemy"}, position = front }
		firing.Update(bot, combat, {}, {}, enemy, {distance = 30, yawError = 1}, nil, nil, 0.01)
		covers += combat.engageCover and 1 or 0
		delay += combat.reactionTimer + 0.01 -- Firing.Update already consumed the first tick.
	end
	return covers, delay
end
local lowCover, slow = engage(0)
local highCover, fast = engage(100)
assert(highCover > lowCover and fast < slow)
local suppressorCover, normalDelay = engage(50, "suppressor", 1)
local rusherCover, quickDelay = engage(50, "rusher", 0.8)
assert(suppressorCover > rusherCover and math.abs(quickDelay / normalDelay - 0.8) < 0.00001)
print("PASS: cover preference and reaction time")

local objectives = loadModule("Objectives/init")
perception.ResetLast()
perception.NoteSpotted(1, { id = 21, position = hotspot })
perception.NoteSpotted(1, { id = 22, position = hotspot })
unit.combat = {}
local function huntWithoutFlag()
	return objectives.Hunt(unit, { trans = origin }, 0.1, {})
end
assert(not huntWithoutFlag())
set("battle", 100)
assert(huntWithoutFlag() and destination == hotspot)
loadModule("Bounds").IsOutside = yes
assert(not huntWithoutFlag())
loadModule("Bounds").IsOutside = no
loadModule("Water").IsDeep = yes
assert(not huntWithoutFlag())
print("PASS: no-objective battle response respects combat area and deep water")
