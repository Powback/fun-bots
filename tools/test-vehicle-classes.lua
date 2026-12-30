-- Deterministic test for per-class vehicle edges (the bake's classes / edgeMasks): a masked edge is open only to
-- the classes in its mask, the class of a vehicle comes from its blueprint partition, and parts are per class.
--   tools/lua54 tools/test-vehicle-classes.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
function class(p_Name)
	local c = {}
	c.__index = c
	return setmetatable(c, { __call = function(cls, ...) local o = setmetatable({}, cls); if o.__init then o:__init(...) end; return o end })
end
Logger = function() return { Write = function() end, Warning = function() end, Error = function() end } end
Debug = { Server = { PATH = false } }
Events = { Subscribe = function() end, Dispatch = function() end }
NetEvents = Events
SharedUtils = { GetTime = function() return 0 end, GetLevelName = function() return 'Levels/TEST/TEST' end }
RayCastFlags = { DontCheckWater = 1, DontCheckCharacter = 2, DontCheckRagdoll = 4 }
Vec3 = function(x, y, z)
	return { x = x, y = y, z = z, Distance = function(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2) end }
end
package.preload['NodeCollection'] = function() return {} end
package.preload['__shared/Utils/MinHeap'] = function() return dofile(HERE .. '/ext/Shared/Utils/MinHeap.lua') end
local nz = dofile(HERE .. '/ext/Server/NavZones.lua')
-- 0 - 1 - 2: the edge 1-2 passes a guardrail only IFV (2) and MBT (4) break: mask 6
local vehicle = {
	points = { { 0, 0, 0, 5, 0, 0 }, { 10, 0, 0, 5, 0, 0 }, { 20, 0, 0, 5, 0, 0 } },
	edges = { { 0, 1, 10, {}, 0, {}, 0 }, { 1, 2, 10, {}, 0, {}, 0 } },
	classes = { { bit = 1, name = 'Light/Armored', vehicles = { 'vehicles/humveearmored/humveearmored' } },
		{ bit = 2, name = 'IFV/IFV', vehicles = { 'vehicles/lav25/lav25' } }, { bit = 4, name = 'MBT/MBT', vehicles = { 'vehicles/t90/t90' } } },
	edgeMasks = { ['1'] = 6 },
}
nz:_Build({ points = {}, edges = {}, zones = {}, vehicle = vehicle })
local mesh = nz:GetVehicleMesh()
local function controllable(p_Partition) return { data = { partition = { name = p_Partition } } } end
local humvee = nz:VehicleClassBit(mesh, controllable('Vehicles/HumveeArmored/HumveeArmored'))
local tank = nz:VehicleClassBit(mesh, controllable('Vehicles/T90/T90'))
local unknown = nz:VehicleClassBit(mesh, controllable('Vehicles/Unknown/Unknown'))
assert(humvee == 1 and tank == 4 and unknown == 0, 'classes from the blueprint partition, case-insensitive')
assert(nz:Route(mesh, 1, 3, nil, nil, tank) ~= nil, 'a tank drives through the guardrail')
assert(nz:Route(mesh, 1, 3, nil, nil, humvee) == nil, 'a transport does not')
assert(nz:Route(mesh, 1, 3, nil, nil, unknown) == nil, 'an unclassified vehicle keeps masked edges closed')
assert(nz:Route(mesh, 1, 3) ~= nil, 'no class: the mesh as baked')
local tankParts, humveeParts = nz:ClassParts(mesh, tank), nz:ClassParts(mesh, humvee)
assert(tankParts[1] == tankParts[3], 'one part for the tank')
assert(humveeParts[1] == humveeParts[2] and humveeParts[2] ~= humveeParts[3], 'two parts for the transport')
-- what it gets to from a point: one-way connections (element 7) only in their direction
nz:_Build({ points = {}, edges = {}, zones = {}, vehicle = { points = vehicle.points, edges = { { 0, 1, 10, {}, 0, {}, 1 }, { 1, 2, 10, {}, 0, {}, 0 } },
	classes = vehicle.classes, edgeMasks = vehicle.edgeMasks } })
local s_OneWay = nz:GetVehicleMesh()
assert(#nz:Reach(s_OneWay, 1, tank) == 3 and nz:Reach(s_OneWay, 3, tank)[1] == nil and nz:Reach(s_OneWay, 1, humvee)[3] == nil, 'one-way')
-- a mesh without classes: no class bit, every edge open
nz:_Build({ points = {}, edges = {}, zones = {}, vehicle = { points = vehicle.points, edges = vehicle.edges } })
assert(nz:VehicleClassBit(nz:GetVehicleMesh(), controllable('Vehicles/T90/T90')) == nil)
-- junction kinks (rm24 tightTurns): A(0) - J(1) - B(2) is the short way with a kink at J; the bypass A - B (edge 2)
-- is longer. A vehicle route takes the bypass; a route without a class (soldiers) keeps the short way.
nz:_Build({ points = {}, edges = {}, zones = {}, vehicle = {
	points = { { 0, 0, 0, 5, 0, 0 }, { 10, 0, 0, 5, 0, 0 }, { 10, 0, 10, 5, 0, 0 } },
	edges = { { 0, 1, 10, {}, 0, {}, 0 }, { 1, 2, 10, {}, 0, {}, 0 }, { 0, 2, 30, {}, 0, {}, 0 } },
	classes = { { bit = 1, name = 'transport', vehicles = { 'humvee' } } },
	tightTurns = { { 1, 0, 1, 2 } } } })
local km = nz:GetVehicleMesh()
local viaV = nz:Route(km, 1, 3, nil, nil, 1)
assert(viaV ~= nil and #viaV == 2, 'vehicle: the bypass, got ' .. (viaV and #viaV or 'nil') .. ' points')
local viaS = nz:Route(km, 1, 3)
assert(viaS ~= nil and #viaS == 3, 'no class: the short way through the junction')
-- with class bits (5th value) only for those: a tank turns on the spot
nz:_Build({ points = {}, edges = {}, zones = {}, vehicle = {
	points = { { 0, 0, 0, 5, 0, 0 }, { 10, 0, 0, 5, 0, 0 }, { 10, 0, 10, 5, 0, 0 } },
	edges = { { 0, 1, 10, {}, 0, {}, 0 }, { 1, 2, 10, {}, 0, {}, 0 }, { 0, 2, 30, {}, 0, {}, 0 } },
	classes = { { bit = 1, name = 'transport', vehicles = { 'humvee' } }, { bit = 4, name = 'tank', vehicles = { 't90' } } },
	tightTurns = { { 1, 0, 1, 1, 1 } } } })
assert(#nz:Route(nz:GetVehicleMesh(), 1, 3, nil, nil, 1) == 2 and #nz:Route(nz:GetVehicleMesh(), 1, 3, nil, nil, 4) == 3, 'only the car goes round')
-- a gap the bake only guessed a way across (element 5 = 1), and a guardrail on the short way: the longer sure way; the guess
-- when there is no other. The guardrail is no narrow passage: it only breaks at speed
local function ways(p_Kind, p_Clearance, p_Mask, p_Long)
	local s_Edges = { { 0, 2, 20, {}, p_Kind, {}, 0, p_Clearance } }
	if p_Long then s_Edges[2] = { 0, 1, 40, {}, 0, {}, 0, 5 }; s_Edges[3] = { 1, 2, 40, {}, 0, {}, 0, 5 } end
	nz:_Build({ points = {}, edges = {}, zones = {}, vehicle = { points = { { 0, 0, 0, 5, 0, 0 }, { 10, 0, 40, 5, 0, 0 }, { 20, 0, 0, 5, 0, 0 } },
		edges = s_Edges, classes = vehicle.classes, edgeMasks = { ['0'] = p_Mask } } })
	return #nz:Route(nz:GetVehicleMesh(), 1, 3, nil, nil, 4), nz:GetVehicleMesh().Neighbours[1][1]
end
assert(ways(1, nil, nil, true) == 3 and ways(1, nil, nil, false) == 2, 'guessed gap: only without another way')
assert(ways(0, 5, nil, true) == 2, 'sure short way')
local viaRail, rail = ways(0, 0.6, 6, true)
assert(viaRail == 3 and rail.Unsure == 1 and rail.Narrow == nil and not rail.Tight, 'through the guardrail only without another way')
local _, lane = ways(0, 1.6, nil, true)
assert(lane.Narrow ~= nil, 'a narrow lane stays one')
-- roads (9th value: how much of the edge lies on one): the street 0 - 2 - 1 beats the shorter way 0 - 1 over open ground
-- until it is half as long again; a mesh whose edges do not say it is as before
local function byRoad(p_Street, p_Known)
	local function e(a, b, l, r) return { a, b, l, {}, 0, {}, 0, 5.0, p_Known and r or nil } end
	nz:_Build({ points = {}, edges = {}, zones = {}, vehicle = { points = { { 0, 0, 0, 5, 0, 0 }, { 100, 0, 0, 5, 0, 0 }, { 50, 0, 40, 5, 0, 0 } },
		edges = { e(0, 1, 100, 0.0), e(0, 2, p_Street / 2, 1.0), e(2, 1, p_Street / 2, 1.0) } } })
	return #nz:Route(nz:GetVehicleMesh(), 1, 2)
end
assert(byRoad(140, true) == 3 and byRoad(160, true) == 2 and byRoad(140, false) == 2, 'the street unless the detour is long')
-- a gap too tight for the tank's body (10th value, class bits): the tank goes round, the transport through, and the tank
-- through it too when there is no other way
local function bySize(p_Class, p_Round)
	local function e(a, b, l, tight) return { a, b, l, {}, 0, {}, 0, 5.0, 1.0, tight } end
	nz:_Build({ points = {}, edges = {}, zones = {}, vehicle = { points = { { 0, 0, 0, 5, 0, 0 }, { 100, 0, 0, 5, 0, 0 }, { 50, 0, 40, 5, 0, 0 } },
		edges = p_Round and { e(0, 1, 100, 4), e(0, 2, 70, 0), e(2, 1, 70, 0) } or { e(0, 1, 100, 4) } } })
	return #nz:Route(nz:GetVehicleMesh(), 1, 2, nil, nil, p_Class)
end
assert(bySize(4, true) == 3 and bySize(1, true) == 2 and bySize(4, false) == 2, 'a tank does not squeeze through while there is another way')
print('PASS: per-class edges: tanks through the guardrail, transports not, parts per class, classes from the blueprint, junction kinks take the bypass, guessed gaps and guardrails last')
