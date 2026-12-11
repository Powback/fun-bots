-- Deterministic test for the in-engine verification of the baked meshes: it reports points off the engine's
-- ground and vehicle edges that meet a static face, and it changes NOTHING (no point moves, no edge goes).
--   tools/lua54 tools/test-nav-verify.lua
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
Utilities = { GetTime = function() return 0 end }
RayCastFlags = { DontCheckWater = 1, DontCheckCharacter = 2, DontCheckRagdoll = 4, CheckDetailMesh = 8 }
Vec3 = function(x, y, z)
	return { x = x, y = y, z = z,
		Distance = function(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2) end,
		Clone = function(a) return Vec3(a.x, a.y, a.z) end }
end
package.preload['NodeCollection'] = function() return {} end
package.preload['__shared/Utils/MinHeap'] = function() return dofile(HERE .. '/ext/Shared/Utils/MinHeap.lua') end
-- the engine: ground at 0 everywhere except a 3 m pad at z 100 (the bake put the points at 0 there); a wall
-- across the line at x 5 for z in [-1, 1], a dynamic prop across the line at x 5 for z in [49, 51]
local walls = { { 5, -1, 1, 'StaticPhysicsEntity' }, { 5, 49, 51, 'DynamicPhysicsEntity' }, { 1, 199, 201, 'StaticPhysicsEntity' }, { 1, 699, 701, 'StaticPhysicsEntity' } } -- the last: a wall the bake did not mark (point 8) -- the last: a face 1 m to +x of the cover point
RaycastManager = { CollisionRaycast = function(_, p_From, p_To)
	if p_From.x == p_To.x and p_From.z == p_To.z then
		local y = math.abs(p_From.z - 100) < 2 and 3 or 0
		if p_To.y <= y and y <= p_From.y then return { { position = Vec3(p_From.x, y, p_From.z), normal = Vec3(0, 1, 0) } } end
		return {}
	end
	for _, w in ipairs(walls) do
		local t = (p_To.x ~= p_From.x) and (w[1] - p_From.x) / (p_To.x - p_From.x) or -1
		local z = p_From.z + t * (p_To.z - p_From.z)
		if t >= 0 and t <= 1 and z >= w[2] and z <= w[3] then
			return { { position = Vec3(w[1], p_From.y, z), normal = Vec3(1, 0, 0), rigidBody = { typeInfo = { name = w[4] } } } }
		end
	end
	return {}
end }
local nz = dofile(HERE .. '/ext/Server/NavZones.lua')
local vp = { { 0, 0, 0, 55, 0, 0 }, { 10, 0, 0, 55, 0, 0 }, { 0, 0, 50, 55, 0, 0 }, { 10, 0, 50, 55, 0, 0 },
	{ 0, 0, 100, 55, 0, 0 }, { 10, 0, 100, 55, 0, 0 } }
local ve = { { 0, 1, 10, {}, 0, {}, 0 }, { 2, 3, 10, {}, 0, {}, 0 }, { 4, 5, 10, {}, 0, {}, 0 } }
nz:_Build({ points = { { 0, 0, 0, 5, 0, 0 }, { 0, 0, 100, 5, 0, 0 }, { 0, 0, 200, 5, 1, 16, 0, 1 }, { 0, 0, 300, 5, 1, 16, 0, 4 }, { 0, 0, 400, 5, 0, 0 }, { 0, 0, 500, 5, 0, 0 }, { 0, 0, 600, 5, 0, 0 }, { 0, 0, 700, 5, 0, 0 } }, edges = {}, zones = {}, vehicle = { points = vp, edges = ve } })
local n = 0
while not nz:VehicleCheckStep() do n = n + 1; assert(n < 200) end
local mesh, walk = nz:GetVehicleMesh(), nz:GetMesh()
for i = 1, 6 do assert(mesh.Points[i].Y == 0, 'no vehicle point moved') end
assert(walk.Points[2].Y == 0, 'no walk point moved')
for a = 1, 6 do for _, e in ipairs(mesh.Neighbours[a]) do assert(not e.Removed, 'no edge removed') end end
local function line(p) for _, l in ipairs(logged) do if l:find(p) then return l end end end
assert(line('nav verify walk heights: 1 of 8 points'), tostring(line('nav verify walk')))
assert(line('nav verify cover directions: 1 agree, 1 disagree'), tostring(line('nav verify cover')))
assert(line('nav verify cover missed: 1 of 8 sampled.*b0:S1.0'), tostring(line('nav verify cover missed')))
assert(line('nav verify vehicle heights: 2 of 6 points'), tostring(line('nav verify vehicle heights')))
assert(line('nav verify vehicle edges: 1 of 3 meet a static face'), tostring(line('nav verify vehicle edges')))
assert(line('nav verify blocked edges: 5,0,Sc'), tostring(line('nav verify blocked edges')))
-- directional cover: bit 0 = +x HIGH, bit 2 = +z LOW
local pt = { X = 0, Z = 0, CoverLow = 4, CoverHigh = 1 }
assert(nz:CoveredFrom(pt, Vec3(10, 0, 1), true), 'a threat at +x: high cover counts standing')
assert(not nz:CoveredFrom(pt, Vec3(0, 0, 10), true) and nz:CoveredFrom(pt, Vec3(0, 0, 10), false), 'a threat at +z: low cover only when crouched')
assert(not nz:CoveredFrom(pt, Vec3(-10, 0, 0), false), 'no cover toward -x')
print('PASS: verification reports heights and blocked edges, ignores dynamic bodies, changes nothing; cover directions')
