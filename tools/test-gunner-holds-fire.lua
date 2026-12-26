-- VehicleAttacking:Fire: the gunner holds his fire with own men next to the target or in the line of fire.
--   tools/lua54 tools/test-gunner-holds-fire.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
local now, players = 0, {}
function class() local c = {}; c.__index = c; return setmetatable(c, { __call = function(cls) return setmetatable({}, cls) end }) end
local function at(x, y, z) return { soldier = { worldTransform = { trans = { x = x, y = y, z = z } } } } end
package.loaded['__shared/Utilities'] = { GetTime = function() return now end,
	GetSeatedPosition = function(_, p) return p.Vehicle or p.soldier.worldTransform.trans end }
package.loaded.Vehicles = { IsNotVehicleTerrain = function(_, v) return v ~= 'helicopter' end }
VehicleTerrains, EntryInputActionEnum = { Air = 1 }, { EIAFire = 1 }
PlayerManager = { GetPlayersByTeam = function() return players end }
dofile(HERE .. '/ext/Server/Bot/VehicleAttacking.lua')
local gunner, fired = at(500, 0, 500), false -- the soldier's own place is stale in a vehicle
gunner.controlledControllable = { transform = { trans = { x = 0, y = 0, z = 0 } } }
local bot = { m_Player = gunner, m_ActiveVehicle = 'tank', _ShootPlayer = at(80, 0, 0), _SetInput = function() fired = true end }
local function fires(mate)
	now, fired, players = now + 1, false, { gunner, mate }
	g_VehicleAttacking:Fire(bot)
	return fired
end
assert(fires(nil) and fires(at(80, 0, 9)) and fires(at(-5, 0, 0)) and fires(at(120, 0, 0)), 'nobody near')
assert(not fires(at(76, 0, 4)), 'in a melee with the target')
assert(not fires(at(40, 0, 1)) and fires(at(40, 0, 2)) and fires(at(40, 6, 0)), 'in the line of fire')
assert(fires(at(3, 0, 0)), 'beside the hull')
local crew = at(80, 0, 1); crew.attachedControllable = {}
assert(fires(crew), 'men in a vehicle are not looked at')
bot._ShootPlayer.Vehicle = { x = 0, y = 0, z = 90 }
assert(fires(at(80, 0, 0)) and not fires(at(0, 0, 88)), 'an enemy in a vehicle is where the vehicle is')
bot.m_ActiveVehicle = 'helicopter'
assert(fires(at(0, 0, 88)), 'aircraft as before')
print('PASS: the gunner holds his fire with own men at the target or in the line')
