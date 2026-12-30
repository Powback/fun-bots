-- A vehicle can report NaN as position or velocity (seen around the time one was destroyed). Bots must not aim with it: NaN in the
-- aim of a bot crashes the server.  tools/lua54 tools/test-broken-position.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
local NAN = 0.0 / 0.0
function class(n)
	local c = _G[n] or {}
	c.__index = c
	return setmetatable(c, { __call = function(cls, ...)
		local o = setmetatable({}, cls)
		if cls.__init then cls.__init(o, ...) end
		return o
	end })
end
local function V(x, y, z) return { x = x, y = y, z = z } end
Vec3 = setmetatable({ zero = V(0, 0, 0) }, { __call = function(_, x, y, z) return V(x, y, z) end })
SharedUtils = { GetTime = function() return 0 end, GetTimeNS = function() return 0 end }
MathUtils = { GetRandom = function(_, a, b) return (a + b) / 2 end, GetRandomInt = function(_, a) return a end }
Events = { Subscribe = function() end }
Debug = { Server = { BOT = false } }
Logger = function() return { Warning = function(_, m) WARNED = m end, Write = function() end } end
Config = setmetatable({}, { __index = function() return 1.0 end })
Registry = { BOT = setmetatable({}, { __index = function() return 1.0 end }), VEHICLES = {} }
package.loaded['__shared/Config'] = {}
VehicleTypes = { NoVehicle = 0, MavBot = 98, MobileArtillery = 99, Plane = 5 }
BotActionFlags = { ReviveActive = 1, RepairActive = 2 }
WeaponTypes = { Sniper = 5, LMG = 4, Rocket = 8, Grenade = 9 }
local utilities = dofile(HERE .. '/ext/Shared/Utilities.lua')
utilities.getTargetHeight = function() return 1.0 end
package.loaded['__shared/Utilities'] = utilities
local no = function() return false end
package.loaded.Vehicles = { IsAirVehicle = no, IsVehicleType = no, IsAAVehicle = no, IsGunship = no, IsChopper = no,
	GetSpeedAndDrop = function() return 300.0, 9.0 end }
Bot = {}
Bot.__index = Bot
dofile(HERE .. '/ext/Server/Bot/BotAimError.lua')
dofile(HERE .. '/ext/Server/Bot/VehicleAiming.lua')
dofile(HERE .. '/ext/Server/Bot/BotAiming.lua')
dofile(HERE .. '/ext/Server/PidController.lua')

PhysicsEntity = function(e) return e end
local function man(pos, vel) return { name = 'BOT', soldier = { worldTransform = { trans = pos }, velocity = vel, weaponsComponent = {} } } end
local function fine(n) return n - n == 0 end
local function bot(own, target, vel, in_vehicle)
	local b = setmetatable({ m_Player = man(own, V(0, 0, 0)), _Shoot = true, _ShootPlayer = man(target, vel), _ShootPlayerVehicleType = 0,
		_VehicleMovableId = -1, _DistanceToPlayer = 50.0, _TargetYaw = 1.5, _TargetPitch = 0.25, m_Inaccuracy = 0.5, _KnifeWayPositions = {}, _ActiveAction = 0,
		_AimVelX = 0.0, _AimVelY = 0.0, _AimVelZ = 0.0, _AimDriftYaw = 0.0, _AimDriftPitch = 0.0, _AimAcquireYaw = 0.0, _AimAcquirePitch = 0.0,
		_AimFlinchYaw = 0.0, _AimFlinchPitch = 0.0, m_ActiveWeapon = { type = 1, bulletSpeed = 300.0, bulletDrop = 9.0 },
		m_Input = { authoritativeAimingYaw = 2.0, authoritativeAimingPitch = 0.0 } }, Bot)
	b.m_Player.controlledEntryId = 1
	if in_vehicle then g_VehicleAiming:UpdateAimingVehicle(b, true, 0.05) else b:UpdateAiming(0.05) end
	return b
end
local here, there, bad = V(0, 0, 0), V(30, 0, 40), V(NAN, NAN, NAN)
for _, in_vehicle in ipairs({ true, false }) do
	local where = in_vehicle and ' (in a vehicle)' or ' (on foot)'
	local b = bot(here, there, V(1, 0, 0), in_vehicle)
	assert(fine(b._TargetYaw) and b._TargetYaw ~= 1.5 and b._DistanceToPlayer > 49, 'a good target is aimed at' .. where)
	for what, args in pairs({ ['own position'] = { bad, there, here }, ['position of the target'] = { here, bad, here },
		['velocity of the target'] = { here, there, bad } }) do
		b = bot(args[1], args[2], args[3], in_vehicle)
		assert(fine(b._TargetYaw) and fine(b._TargetPitch) and fine(b._DistanceToPlayer) and fine(b._AimVelX), 'broken ' .. what .. where)
	end
end
assert(WARNED, 'the log names it')

local b = bot(here, there, here, true)
b._TargetYaw, b._TargetPitch = NAN, 1 / 0
b:ApplyVehicleYaw()
assert(b.m_Input.authoritativeAimingYaw == 2.0 and b._TargetPitch == 0.0, 'the game never gets NaN as aim')
b._TargetYaw = 3.0
b:ApplyVehicleYaw()
assert(b.m_Input.authoritativeAimingYaw == 3.0, 'a good aim is used')

local pid = PidController(10, 60, 0.067, 1.0)
assert(pid:Update(NAN, 0.05) == 0 and fine(pid:Update(0.01, 0.05)) and pid:Update(1, 0.05) == 1.0, 'one bad error does not stay in the controller')
print('PASS: broken positions and velocities never reach the aim of a bot')
