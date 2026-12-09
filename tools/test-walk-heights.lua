-- Deterministic test for the in-engine walk mesh height check: points move to the engine ground, a ramp edge
-- stays, a retaining-wall edge (same height step, midpoint ground at one end) and a 4 m step are removed.
--   tools/lua54 tools/test-walk-heights.lua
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
-- the engine ground as a function of x: 0..10 flat at 10; 10..15 a ramp up to 13; a 3 m wall at x = 20; a 4 m drop at x = 30
local function groundAt(x)
	if x < 10 then return 10.0 end
	if x < 15 then return 10.0 + (x - 10) * 0.6 end
	if x < 20 then return 13.0 end
	if x < 30 then return 16.0 end
	return 12.0
end
RaycastManager = { CollisionRaycast = function(_, p_From, p_To)
	local y = groundAt(p_From.x)
	if p_To.y <= y and y <= p_From.y then return { { position = Vec3(p_From.x, y, p_From.z), normal = Vec3(0, 1, 0) } } end
	return {}
end }
local nz = dofile(HERE .. '/ext/Server/NavZones.lua')
-- the bake thought everything was at y = 10 (no height data): points every 5 m along x
local points, edges = {}, {}
for i = 0, 7 do points[#points + 1] = { i * 5, 10.0, 0, 5, 0, 0 } end
for i = 0, 6 do edges[#edges + 1] = { i, i + 1, 5.0, {}, 0, {}, 0 } end
nz:_Build({ points = points, edges = edges, zones = {} })
local n = 0
while not nz:_WalkHeightStep() do n = n + 1; assert(n < 100) end
local mesh = nz:GetMesh()
local function y(i) return mesh.Points[i].Y end
assert(y(1) == 10 and y(3) == 10 and math.abs(y(4) - 13) < 0.01 and y(5) == 16 and y(7) == 12, 'points moved to the engine ground')
local function removed(a, b)
	for _, e in ipairs(mesh.Neighbours[a]) do if e.To == b then return e.Removed == true end end
	error('no edge ' .. a .. '-' .. b)
end
assert(not removed(1, 2) and not removed(2, 3), 'flat edges stay')
assert(not removed(3, 4), 'the ramp (3 m over 5 m, midpoint half-way up) stays')
assert(removed(4, 5) and removed(5, 4), 'the 3 m retaining wall (midpoint ground at the low end) is removed both ways')
assert(not removed(5, 6), 'flat at 16 stays')
assert(removed(6, 7), 'the 4 m drop is removed')
assert(logged[#logged]:find('walk mesh heights checked in%-engine: 5 of 8 points moved'), logged[#logged])
assert(logged[#logged]:find('2 of 7 edges removed'), logged[#logged])
print('PASS: walk points snap to the engine ground, ramps stay, walls and cliffs are removed')
