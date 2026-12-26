-- Utilities:GetSeatedPosition: where a player in a vehicle is.  tools/lua54 tools/test-seated-position.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
function class() local c = {}; c.__index = c; return setmetatable(c, { __call = function(cls) return setmetatable({}, cls) end }) end
package.loaded['__shared/Config'] = {}
SharedUtils = { GetTime = function() return 0 end, GetTimeNS = function() return 0 end }
Events = { Subscribe = function() end }
local function V(x) return { x = x, Distance = function(a, b) return math.abs(a.x - b.x) end } end
local u = dofile(HERE .. '/ext/Shared/Utilities.lua')
local soldier = { worldTransform = { trans = V(0) } }
local function vehicle(x, kind) return { transform = { trans = V(x) }, Is = function(_, t) return t == kind end } end
assert(u:GetSeatedPosition({ soldier = soldier }).x == 0, 'on foot')
assert(u:GetSeatedPosition({ soldier = soldier, controlledControllable = vehicle(300, 'ServerSoldierEntity') }).x == 0, 'the soldier himself')
assert(u:GetSeatedPosition({ soldier = soldier, controlledControllable = vehicle(3, 'ServerVehicleEntity') }).x == 0, 'his seat')
assert(u:GetSeatedPosition({ soldier = soldier, controlledControllable = vehicle(300, 'ServerVehicleEntity') }).x == 300, 'a stale position')
print('PASS: a player in a vehicle is where the vehicle is')
