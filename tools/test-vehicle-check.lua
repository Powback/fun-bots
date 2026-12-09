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
		-- the z where the segment crosses the wall's plane (not the segment's start)
		local t = (p_To.x ~= p_From.x) and (w[1] - p_From.x) / (p_To.x - p_From.x) or 0
		local z = p_From.z + t * (p_To.z - p_From.z)
		if (p_From.x - w[1]) * (p_To.x - w[1]) <= 0 and z >= w[2] and z <= w[3]
			and (w[4] == nil or (p_From.y >= w[4] and p_From.y <= w[5])) then
			return { { position = Vec3(w[1], p_From.y, p_From.z), normal = Vec3(1, 0, 0), rigidBody = { typeInfo = { name = 'StaticPhysicsEntity' } } } }
		end
	end
	return {}
end
RaycastManager = { CollisionRaycast = function(_, p_From, p_To)
	if p_From.x == p_To.x and p_From.z == p_To.z then -- ground probes: a 3 m wall top from x 8 at z 200, a ramp at z 250
		local y = 0
		if math.abs(p_From.z - 200) < 2 and p_From.x >= 8 then y = 3 end
		if math.abs(p_From.z - 250) < 2 then y = 0.3 * p_From.x end
		-- z 300: a point standing on a 1.5 m HESCO (two surfaces: its top and the ground); z 350: a bridge deck 8 m over a road
		if math.abs(p_From.z - 300) < 2 and p_From.x >= 8 then return { { position = Vec3(p_From.x, 1.5, p_From.z), normal = Vec3(0, 1, 0) }, { position = Vec3(p_From.x, 0, p_From.z), normal = Vec3(0, 1, 0) } } end
		if math.abs(p_From.z - 350) < 2 then return { { position = Vec3(p_From.x, 8, p_From.z), normal = Vec3(0, 1, 0) }, { position = Vec3(p_From.x, 0, p_From.z), normal = Vec3(0, 1, 0) } } end
		return { { position = Vec3(p_From.x, y, p_From.z), normal = Vec3(0, 1, 0) } }
	end
	return hitWall(p_From, p_To)
end }
local nz = dofile(HERE .. '/ext/Server/NavZones.lua')
-- vehicle mesh: three separate corridors along x, each two points 10 m apart; the walk mesh is empty
local vp = { { 0, 0, 0, 55, 0, 0 }, { 10, 0, 0, 55, 0, 0 }, { 0, 0, 50, 55, 0, 0 }, { 10, 0, 50, 55, 0, 0 }, { 0, 0, 100, 55, 0, 0 }, { 10, 0, 100, 55, 0, 0 },
	{ 0, -7, 150, 55, 0, 0 }, { 10, -7, 150, 55, 0, 0 }, -- corridor 4: baked 7 m under the ground (no terrain heights)
	{ 0, 0, 200, 55, 0, 0 }, { 10, 0, 200, 55, 0, 0 },   -- corridor 5: its far point snaps onto a 3 m wall top
	{ 0, 0, 250, 55, 0, 0 }, { 10, 0, 250, 55, 0, 0 },   -- corridor 6: a 3 m ramp over 10 m (grade 0.3)
	{ 0, 0, 300, 55, 0, 0 }, { 10, 0, 300, 55, 0, 0 },   -- corridor 7: its far point stands on a HESCO (ground under it = 0)
	{ 0, 7, 350, 55, 0, 0 }, { 10, 7, 350, 55, 0, 0 },   -- corridor 8: a bridge deck baked at 7, deck at 8, road at 0
	{ 0, 0, 400, 55, 0, 0 }, { 10, 0, 400, 55, 0, 0 } }  -- corridor 9: the straight line is blocked, a gap 2 m to the side is open
local ve = { { 0, 1, 10, {}, 0, {}, 0 }, { 2, 3, 10, {}, 0, {}, 0 }, { 4, 5, 10, {}, 0, {}, 0 }, { 6, 7, 10, {}, 0, {}, 0 },
	{ 8, 9, 10, {}, 0, {}, 0 }, { 10, 11, 10, {}, 0, {}, 0 }, { 12, 13, 10, {}, 0, {}, 0 }, { 14, 15, 10, {}, 0, {}, 0 }, { 16, 17, 10, {}, 0, {}, 0 } }
-- corridor 1 (z = 0): a wall across the centre line. corridor 2 (z = 50): walls 2 m either side of the line
-- (the 2.5 m flanks hit, the 1.6 m flanks pass). corridor 3 (z = 100): walls 1 m either side (nothing fits).
-- corridor 4 (z = 150): a wall only between the ground and 2 m up; rays from the baked height would pass under it
walls = { { 5, -10, 10 }, { 5, 52, 53 }, { 5, 47, 48 }, { 5, 100.5, 103 }, { 5, 97, 99.5 }, { 5, 140, 160, 0, 2 }, { 8, 199, 201, 0, 3 }, { 5, 399.5, 403 } } -- the wall top's face at x 8; corridor 9's wall from the line to the right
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
assert(mesh.Points[10].Y == 3 and edge(9, 10).Removed == true, 'a point snapped onto a wall top: the horizontal low ray meets its face, the edge is removed')
assert(math.abs(mesh.Points[12].Y - 3) < 0.01 and not edge(11, 12).Removed, 'a ramp of grade 0.3 stays')
assert(mesh.Points[14].Y == 0 and not edge(13, 14).Removed, 'a point on a HESCO goes to the ground under it (no step, no wall in this stub)')
assert(mesh.Points[15].Y == 8 and mesh.Points[16].Y == 8 and not edge(15, 16).Removed, 'a bridge deck keeps the surface nearest the baked height')
assert(not edge(17, 18).Removed and edge(17, 18).Narrow and edge(17, 18).Corners[1] and edge(17, 18).Corners[1].z < 399, 'blocked straight, bent through the gap on the open side: ' .. tostring(edge(17, 18).Corners[1] and edge(17, 18).Corners[1].z))
local summary
for _, l in ipairs(logged) do if l:find('vehicle mesh checked in%-engine') then summary = l end end
assert(summary and summary:find('6 of 9 edges blocked') and summary:find('2 narrow ones restored') and summary:find('3 such links too narrow'), tostring(summary))
print('PASS: centre wall removed, narrow link restored at 1.6 m, too-narrow link stays removed')
