-- The remote drive (VehicleMovement) in a closed loop with a car model: turning circle 6 m, sideways grip 6 m/s^2, the
-- engine's input signs (a car backing up with the wheels to the left swings its nose to the right). Roads are lines with
-- room beside them; the car has to reach the end and stay inside.   tools/lua54 tools/test-drive-model.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
function class() local c = {}; c.__index = c
	return setmetatable(c, { __call = function(cls, ...) local o = setmetatable({}, cls); if o.__init then o:__init(...) end; return o end }) end
local nop = function() end
Logger = function() return { Write = nop, Warning = nop, Error = nop } end
Events = { Subscribe = nop, Dispatch = nop }
Hooks, NetEvents = { Install = nop }, Events
BotMoveSpeeds = { NoMovement = 0, VerySlowProne = 1, SlowCrouch = 2, Normal = 3, Sprint = 4, Backwards = -1 }
BotMoveModes = { Standstill = 0, Paths = 2 }
VehicleTypes = { Tank = 2, IFV = 3, AntiAir = 4, AMTRAC = 5, Gunship = 6, StationaryAA = 7 }
VehicleTerrains, VehicleAttackModes, BotActionFlags = { Air = 2 }, {}, {}
EntryInputActionEnum = { EIAThrottle = 1, EIABrake = 2, EIAYaw = 3, EIARoll = 4, EIAPitch = 5 }
CharacterPoseType, Config, Registry = {}, {}, { BOT = {}, VEHICLES = {}, COMMON = {} }
Debug = { Vars = {}, Server = {} }
Vec3 = function(x, y, z) return { x = x, y = y, z = z, Distance = function(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2) end } end
local now = 0.0
local utilities = { GetTime = function() return now end, GetPitchFromEuler = function() return 0 end }
SharedUtils, Utilities = utilities, utilities
PlayerManager = { GetPlayers = function() return {} end }
EntityManager = { GetIterator = function() return { Next = nop } end }
RayCastFlags = { DontCheckWater = 1, DontCheckCharacter = 2, DontCheckRagdoll = 4 }
RaycastManager = { CollisionRaycast = function(_, a, b) return a.x == b.x and a.z == b.z and { { position = b } } or {} end } -- ground, no walls
for _, name in ipairs({ 'NodeCollection', 'PathSwitcher', 'BotManager', 'GameDirector', 'Globals', 'NavZones', 'PluginManager' }) do
	package.preload[name] = function() return setmetatable({}, { __index = function() return nop end }) end
end
package.preload['__shared/Utilities'] = function() return utilities end
package.preload['Vehicles'] = function() return { IsVehicleType = function() return false end, IsNotVehicleTerrain = function() return true end, IsAirVehicle = function() return false end } end
g_GameDirector, g_BotStates, g_BotCommands = {}, { States = {} }, {}
dofile(HERE .. '/ext/Server/PidController.lua')
dofile(HERE .. '/ext/Server/Bot/VehicleMovement.lua')
local vm = setmetatable({}, VehicleMovement)

---@return number|nil seconds, number widest metres beside the road, number top speed
local function drive(p_Road, p_Room, p_Heading)
	local x, z, h, v, steer, y = p_Road[1][1], p_Road[1][2], math.rad(p_Heading), 0.0, 0.0, 0.0
	local points = {}
	for i = 2, #p_Road do
		points[#points + 1] = { SpeedMode = BotMoveSpeeds.Sprint, Position = Vec3(p_Road[i][1], 0.0, p_Road[i][2]), Clearance = p_Room, Tight = p_Room < 2.5 or nil }
	end
	local input = { SetLevel = function(self, k, value) self[k] = value end }
	local car = { instanceId = 1, transform = {} }
	PhysicsEntity = function() return { velocity = Vec3(math.cos(h) * v, 0, math.sin(h) * v) } end
	local bot = { m_Player = { soldier = {}, controlledControllable = car, controlledEntryId = 0, teamId = 1 }, m_Input = input, _RemoteWalk = {}, _FollowWayPoints = points,
		_VehicleWaitTimer = 0.0, _BrakeTimer = 0.0, m_ActiveSpeedValue = 0, m_ActiveMoveMode = 0, _VehicleMovableId = -1, _TargetPitch = 0, _TargetYaw = 0, ApplyVehicleYaw = function(self) self.m_Input.authoritativeAimingYaw = self._TargetYaw end,
		_Pid_Drv_Yaw = PidController(5, 1.5, 0.007, 1.0), _SetInput = function(_, k, value) input[k] = value end }
	local widest, top, start = 0.0, 0.0, now
	while #points > 0 do
		local dt = 0.05
		now = now + dt
		if now - start > 90.0 then return nil, widest, top end
		local yaw = (h - math.pi / 2) % (2 * math.pi)
		car.transform = { trans = Vec3(x, y, z), forward = Vec3(math.cos(h), 0, math.sin(h)),
			ToQuatTransform = function() return { rotation = { ToEuler = function() return Vec3(-yaw, 0, 0) end } } end }
		input[1], input[2], input[3] = 0, 0, 0
		vm:_UpdateRemoteDrive(bot)
		vm:UpdateTargetMovementVehicle(bot, dt)
		vm:UpdateSpeedOfMovementVehicle(dt, bot, false)
		vm:UpdateYawVehicle(bot, false, false, dt)
		local throttle, brake = input[1], input[2]
		local acc = throttle * (v < 0 and 6.0 or 3.5)
		if brake > 0 then acc = v > 0.3 and -6.0 * brake or (v > -3.0 * brake and -2.5 * brake or 0.0) end
		v = v + acc * dt
		steer = steer + math.max(-3 * dt, math.min(3 * dt, input[3] - steer))
		h = h + v / math.max(6.0, v * v / 6.0) * steer * dt
		x, z = x + math.cos(h) * v * dt, z + math.sin(h) * v * dt
		top = math.max(top, v)
		local off = math.huge
		for i = 1, #p_Road - 1 do
			local a, b = p_Road[i], p_Road[i + 1]
			local dx, dz = b[1] - a[1], b[2] - a[2]
			local t = math.max(0, math.min(1, ((x - a[1]) * dx + (z - a[2]) * dz) / (dx * dx + dz * dz)))
			off = math.min(off, math.sqrt((a[1] + dx * t - x) ^ 2 + (a[2] + dz * t - z) ^ 2))
		end
		widest = math.max(widest, off)
	end
	return now - start, widest, top
end

local function check(name, limit, room, ...)
	local seconds, widest, top = drive(...)
	assert(seconds ~= nil, name .. ': never arrived')
	assert(seconds < limit, string.format('%s: took %.0f s', name, seconds))
	assert(widest < room, string.format('%s: %.1f m off the road', name, widest))
	return top
end
assert(check('a straight road', 20, 0.5, { { 0, 0 }, { 60, 0 }, { 120, 0 } }, 5.0, 0) > 12.0, 'full speed on a straight road')
-- a bend of many small turns after a long straight: braked for in time
local bend = { { 0, 0 }, { 80, 0 } }
for i = 1, 8 do bend[#bend + 1] = { 80 + 10 * math.sin(math.rad(i * 15)), 10 - 10 * math.cos(math.rad(i * 15)) } end
bend[#bend + 1] = { bend[#bend][1] - 20, bend[#bend][2] + 34 }
check('a bend made of small turns', 35, 1.8, bend, 3.0, 0)
-- a chicane between barriers, 2.2 m of room
check('a chicane', 25, 1.2, { { 0, 0 }, { 20, 0 }, { 26, -3.4 }, { 36, -3.4 }, { 42, 0 }, { 60, 0 } }, 2.2, 0)
-- the road begins behind the vehicle, and there is no room for a U-turn: it turns in moves and gets going
check('parked the wrong way round', 45, 9.0, { { 0, 0 }, { 40, 0 }, { 80, 0 } }, 3.0, 180)
check('parked across the road', 35, 6.0, { { 0, 0 }, { 40, 0 }, { 80, 0 } }, 3.0, 90)
print('PASS: a car model follows straights, bends, a chicane and gets out of a wrong parking position')
