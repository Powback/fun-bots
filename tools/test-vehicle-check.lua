-- Deterministic test for the in-engine vehicle edge check: a wall on the centre line removes the edge, a wall
-- a flank ray hits at 2.5 m but not at 1.6 m is restored as a narrow link when it is the only link between
-- two parts, and a flank hit within 1.6 m stays removed (too narrow for a vehicle).
--   tools/lua54 tools/test-vehicle-check.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
function class(p_Name)
	local c = {}
	c.__index = c
	return setmetatable(c, { __call = function(cls, ...) local o = setmetatable({}, cls); if o.__init then o:__init(...) end; return o end })
end
local logged = {}
Logger = function() return { Write = function(_, l) logged[#logged + 1] = l end, Warning = function() end, Error = function() end } end
Debug = { Server = { PATH = false } }
Events = { Subscribe = function() end, Dispatch = function() end }
NetEvents = Events
SharedUtils = { GetTime = function() return 0 end, GetLevelName = function() return 'Levels/TEST/TEST' end }
RayCastFlags = { DontCheckWater = 1, DontCheckCharacter = 2, DontCheckRagdoll = 4, CheckDetailMesh = 8 }
Vec3 = function(x, y, z)
	return { x = x, y = y, z = z,
		Distance = function(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2) end,
		Clone = function(a) return Vec3(a.x, a.y, a.z) end }
end
package.preload['NodeCollection'] = function() return {} end
package.preload['__shared/Utils/MinHeap'] = function() return dofile(HERE .. '/ext/Shared/Utils/MinHeap.lua') end
-- walls as vertical faces: a list of { x, zFrom, zTo } planes at x = const (the rays run along x)
local walls = {}
local function hitWall(p_From, p_To)
	for _, w in ipairs(walls) do
		if (p_From.x - w[1]) * (p_To.x - w[1]) <= 0 and p_From.z >= w[2] and p_From.z <= w[3]
			and (w[4] == nil or (p_From.y >= w[4] and p_From.y <= w[5])) then
			return { { position = Vec3(w[1], p_From.y, p_From.z), normal = Vec3(1, 0, 0), rigidBody = { typeInfo = { name = 'StaticPhysicsEntity' } } } }
		end
	end
	return {}
end
RaycastManager = { CollisionRaycast = function(_, p_From, p_To)
	if p_From.x == p_To.x and p_From.z == p_To.z then return { { position = Vec3(p_From.x, 0, p_From.z), normal = Vec3(0, 1, 0) } } end -- ground probes
	return hitWall(p_From, p_To)
end }
local nz = dofile(HERE .. '/ext/Server/NavZones.lua')
-- vehicle mesh: three separate corridors along x, each two points 10 m apart; the walk mesh is empty
local vp = { { 0, 0, 0, 55, 0, 0 }, { 10, 0, 0, 55, 0, 0 }, { 0, 0, 50, 55, 0, 0 }, { 10, 0, 50, 55, 0, 0 }, { 0, 0, 100, 55, 0, 0 }, { 10, 0, 100, 55, 0, 0 },
	{ 0, -7, 150, 55, 0, 0 }, { 10, -7, 150, 55, 0, 0 } } -- corridor 4: baked 7 m under the ground (no terrain heights)
local ve = { { 0, 1, 10, {}, 0, {}, 0 }, { 2, 3, 10, {}, 0, {}, 0 }, { 4, 5, 10, {}, 0, {}, 0 }, { 6, 7, 10, {}, 0, {}, 0 } }
-- corridor 1 (z = 0): a wall across the centre line. corridor 2 (z = 50): walls 2 m either side of the line
-- (the 2.5 m flanks hit, the 1.6 m flanks pass). corridor 3 (z = 100): walls 1 m either side (nothing fits).
-- corridor 4 (z = 150): a wall only between the ground and 2 m up; rays from the baked height would pass under it
walls = { { 5, -1, 1 }, { 5, 52, 53 }, { 5, 47, 48 }, { 5, 100.5, 103 }, { 5, 97, 99.5 }, { 5, 149, 151, 0, 2 } }
nz:_Build({ points = {}, edges = {}, zones = {}, vehicle = { points = vp, edges = ve } })
nz._WalkCheckDone = true
local n = 0
while not nz:VehicleCheckStep() do n = n + 1; assert(n < 200) end
local mesh = nz:GetVehicleMesh()
local function edge(a, b) for _, e in ipairs(mesh.Neighbours[a]) do if e.To == b then return e end end end
assert(edge(1, 2).Removed == true, 'the centre-line wall removes corridor 1')
assert(edge(3, 4).Removed == false and edge(3, 4).Narrow == true, 'corridor 2 is narrow but drivable: restored as the only link')
assert(edge(5, 6).Removed == true, 'corridor 3 is too narrow at 1.6 m: stays removed')
assert(mesh.Points[7].Y == 0 and mesh.Points[8].Y == 0, 'the sunken corridor was moved to the engine ground')
assert(edge(7, 8).Removed == true, 'the wall at ground height is seen once the points are at the ground')
local summary
for _, l in ipairs(logged) do if l:find('vehicle mesh checked in%-engine') then summary = l end end
assert(summary and summary:find('4 of 4 edges blocked') and summary:find('1 narrow ones restored') and summary:find('1 such links too narrow'), tostring(summary))
print('PASS: centre wall removed, narrow link restored at 1.6 m, too-narrow link stays removed')
