-- NavRoutes:WalkMesh: a way ordered to a position leads over the foot paths from one part of the mesh to the next.
-- tools/lua54 tools/test-walk-mesh.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
function class()
	local c = {}
	c.__index = c
	return setmetatable(c, { __call = function(cls, ...) local o = setmetatable({}, cls); if o.__init then o:__init(...) end; return o end })
end
Logger = function() return { Write = function() end, Warning = function() end, Error = function() end } end
Debug = { Server = { PATH = false } }
Events = { Subscribe = function() end, Dispatch = function() end }
NetEvents = Events
Registry = setmetatable({}, { __index = function() return setmetatable({}, { __index = function() return 0 end }) end })
SharedUtils = { GetTime = function() return 0 end, GetLevelName = function() return 'Levels/TEST/TEST' end }
RayCastFlags = { DontCheckWater = 1, DontCheckCharacter = 2, DontCheckRagdoll = 4 }
Vec3 = function(x, y, z)
	return { x = x, y = y, z = z, Distance = function(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2) end }
end

-- Two bases of 12 points each, 100 m apart. Path 1 leaves the first and links to path 2, which enters the second. Path 3
-- is a road and seems longer, path 4 is for boats: both join the bases directly.
local paths, byId = {}, {}
local function path(index, from, to, step, data)
	local list = {}
	for x = from, to, step do
		local w = { ID = 'p_' .. index .. '_' .. (#list + 1), PathIndex = index, PointIndex = #list + 1, Position = Vec3(x, 0, index), Data = {}, ExtraMode = 0 }
		list[#list + 1], byId[w.ID] = w, w
	end
	list[1].Data = data or {}
	paths[index] = list
	return list
end
local one, two = path(1, 11, 51, 2), path(2, 53, 99, 2)
path(3, 11, 99, 2, { Vehicles = { 'land' } })
path(4, 11, 99, 2, { Vehicles = { 'water' } })
one[#one].Data.Links = { two[1].ID }
one[3].ExtraMode = 1
package.preload['NodeCollection'] = function()
	return { GetPaths = function() return paths end, Get = function(_, id) return byId[id] end, Loops = function() return false end,
		GetFirst = function(_, index) return paths[index][1] end }
end
package.preload['__shared/Utils/MinHeap'] = function() return dofile(HERE .. '/ext/Shared/Utils/MinHeap.lua') end
local nz = dofile(HERE .. '/ext/Server/NavZones.lua')
package.loaded['NavZones'] = nz
local routes = dofile(HERE .. '/ext/Server/NavRoutes.lua')

assert(routes:WalkMesh() == nil, 'no mesh')
local points, edges = {}, {}
for base = 0, 1 do
	for i = 0, 11 do
		points[#points + 1] = { base * 100 + i % 4 * 3, 0, i // 4 * 3, 5, 0, 0 }
		if i % 4 > 0 then edges[#edges + 1] = { #points - 2, #points - 1, 3, {} } end
		if i > 3 then edges[#edges + 1] = { #points - 5, #points - 1, 3, {} } end
	end
end
nz:_Build({ points = points, edges = edges, zones = {}, attach = {
	{ 1, 1, 3, 2, { 11, 0, 1 }, { { 9.5, 0, 0.5 }, { 10, 0, 0.5 } } }, { 2, #two, 12, 2, { 99, 0, 2 }, {} },
	{ 3, 1, 3, 2, { 11, 0, 3 }, {} }, { 3, #paths[3], 12, 2, { 99, 0, 3 }, {} } } })
nz:_LinkJunctions()
for _, p in ipairs(routes:WalkMesh().Points) do assert(p.Z ~= 4, 'not for boats') end
local mesh, walk = nz:GetMesh(), routes:WalkMesh()
assert(walk.MeshPoints == 24 and #mesh.Points == 24 and #walk.Points > 24 and mesh.Points[7] == walk.Points[7], 'the numbers of the mesh stay')
assert(mesh.Part[1] ~= mesh.Part[13] and walk.Part[1] == walk.Part[13], 'two parts, one with the paths')
assert(walk == routes:WalkMesh(), 'the same table')

local route = nz:Route(walk, 1, 13)
assert(route[1] == 1 and route[#route] == 13)
local last, jumps, corner = -1, 0, false
for _, p in ipairs(nz:Positions(walk, route)) do
	assert(p.Position.z ~= 3 and p.Position.z ~= 4 or p.Position.x < 10 or p.Position.x > 99, 'on the foot paths')
	assert(math.abs(p.Position.x - last) <= 10, 'no gap between the way-points')
	assert(p.Position.x >= last, 'never back: the corners of a junction in order')
	last = p.Position.x
	corner = corner or p.Position.x == 10
	if p.Flags & NavZoneFlags.Jump ~= 0 then jumps = jumps + 1 end
end
assert(jumps == 1 and corner, 'the jump of the path and the corner of the junction')
local back = nz:Positions(walk, nz:Route(walk, 13, 1))
jumps = 0
for _, p in ipairs(back) do if p.Flags & NavZoneFlags.Jump ~= 0 then jumps = jumps + 1 end end
assert(jumps == 1 and #back == #nz:Positions(walk, route), 'the same way back')

-- stuck on a connection of the mesh: both know; on a path: it stays the only way, the mesh is not touched
nz:BlockEdge(mesh, 1, 2)
assert(nz:EdgeBetween(walk, 1, 2).Penalty > 0 and nz:EdgeBetween(walk, 1, 2) == nz:EdgeBetween(mesh, 1, 2))
for _ = 1, 20 do nz:BlockEdge(mesh, 1, 2) end
walk = routes:WalkMesh()
assert(nz:Route(walk, 1, 13)[2] ~= 2, 'given up: round it')
local a, b = route[#route // 2], route[#route // 2 + 1]
assert(a > 24 and b > 24)
local function road() -- the way leads over path 3
	for _, p in ipairs(nz:Route(routes:WalkMesh(), 1, 13)) do if p > 24 and walk.Points[p].Z == 3 then return true end end
	return false
end
assert(not road())
for _ = 1, 20 do nz:BlockEdge(walk, a, b) end
assert(nz:EdgeBetween(walk, a, b).Penalty > 0 and road(), 'a foot path given up: the road')
assert(nz:AddEdge(mesh, 4, 7, 3.0, {}) and nz:EdgeBetween(routes:WalkMesh(), 4, 7) ~= nil, 'a new connection of the mesh')
assert(routes:WalkMesh() == walk, 'the same table, penalties on the paths kept')
assert(nz:EdgeBetween(walk, a, b).Penalty > 0)

-- a wall across a foot path: a bot stuck there has it probed, it is closed, and opened once the wall is gone
local walls, rays, now, learned = true, 0, 100, 0
package.preload['__shared/Utilities'] = function() return { GetTime = function() return now end } end
RayCastFlags.DontCheckPhantoms = 8
UpdatePass = { UpdatePass_PostFrame = 1 }
SQL = { Open = function() learned = learned + 1; return false end }
local plain = Vec3
Vec3 = function(x, y, z)
	return setmetatable(plain(x, y, z), { __add = function(p, q) return Vec3(p.x + q.x, p.y + q.y, p.z + q.z) end })
end
RaycastManager = { CollisionRaycast = function(_, from, to)
	rays = rays + 1
	return walls and { { position = Vec3((from.x + to.x) / 2, from.y, (from.z + to.z) / 2) } } or {}
end }
for i = 1, #walk.Points do local p = walk.Points[i]; p.Position = Vec3(p.X, p.Y, p.Z) end
package.loaded['NavRoutes'] = routes
local dynamic = dofile(HERE .. '/ext/Server/NavDynamic.lua')
nz:Unblock(walk, a, b)
for _, pair in ipairs({ { a, b }, { b, a } }) do
	local corners = nz:EdgeBetween(walk, pair[1], pair[2]).Corners
	for i = 1, #corners do corners[i] = Vec3(corners[i].x, corners[i].y, corners[i].z) end
end
assert(not road(), 'the foot path is open')
dynamic:ReportStuck(walk, a, b)
dynamic:OnEngineUpdate(0)
assert(rays > 0 and nz:EdgeBetween(walk, a, b).Removed and road(), 'closed at the first stuck bot: the road')
walls, now = false, now + 30
dynamic:OnEngineUpdate(0)
assert(not nz:EdgeBetween(walk, a, b).Removed and not road(), 'the wall is gone: open again')
assert(learned == 0, 'only connections of the mesh are kept for the next round')
-- other waypoints: built anew
nz:_LinkJunctions()
assert(routes:WalkMesh() ~= walk)
print('PASS: ordered ways over mesh and foot paths: one part, links, jumps, blocked connections')
