-- Vehicles:SetSeats: another mod gave the guns to other seats.  tools/lua54 tools/test-vehicle-seats.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
function class() local c = {}; c.__index = c; return setmetatable(c, { __call = function(cls) return setmetatable({}, cls) end }) end
Logger = function() return { Write = function() end } end
Debug, Registry, Config = { Server = {} }, {}, {}
VehicleTypes, VehicleTerrains, VehicleAttackModes = { IFV = 3 }, {}, {}
Vec3 = setmetatable({ zero = { x = 0, y = 0, z = 0 } }, { __call = function(_, x, y, z) return { x = x, y = y, z = z } end })
package.loaded['__shared/Constants/VehicleData'], package.loaded['__shared/Utilities'] = true, {}
VehicleData = { IFV = { Type = 3, Parts = { { 10, 11 }, 25, -1, -1 }, Speed = { { 200, 20 }, 610, 350, 350 }, Drop = { { 4.9, 0.0 }, 9.81, 9.81, 9.81 },
	Offset = { { Vec3(1, 0, 0), Vec3(2, 0, 0) }, Vec3(3, 0, 0), Vec3(0, 0, 0) }, FirstPassengerSeat = 3 } }
local v = dofile(HERE .. '/ext/Server/Vehicles.lua')
local d = VehicleData.IFV
assert(v:GetPartIdForSeat(d, 0, 2) == 11 and v:GetAvailableWeaponSlots(d, 0) == 2)
for _ = 1, 2 do -- sent again: the same
	v:SetSeats('IFV', { 0.0, 1.0, 2.0 })
	assert(v:GetPartIdForSeat(d, 0, 1) == -1 and v:GetAvailableWeaponSlots(d, 0) == 0, 'the driver has no gun')
	assert(v:GetPartIdForSeat(d, 1, 2) == 11 and v:GetPartIdForSeat(d, 2, 1) == 25 and v:GetPartIdForSeat(d, 3, 1) == -1, 'gunner, commander')
	assert(v:GetOffsets(d, 1, 1).x == 1 and v:GetOffsets(d, 0, 1).x == 0 and v:GetSpeedAndDrop(d, 1, 1) == 200)
	assert(not v:IsPassengerSeat(d, 2) and v:IsPassengerSeat(d, 3), 'the commander is crew')
end
v:SetSeats('Unknown', { 0 }); v:SetSeats('IFV', nil)
print('PASS: seats of a vehicle set by another mod')
