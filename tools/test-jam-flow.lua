-- JamFlow: a jammed narrow passage gets one direction: the majority's; routes against it take the way round, who only
-- stands in it steps out.  tools/lua54 tools/test-jam-flow.lua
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
local flow = dofile(HERE .. '/ext/Server/JamFlow.lua')
-- a gangway 1 - 2 - 3 - 4 - 5 (2 to 4 narrow, with a bend) and a longer way round 1 - 6 - 5
nz:_Build({ points = { { 0, 0, 0, 5, 0, 0, 0, 0 }, { 5, 0, 0, 0.5, 0, 0, 0, 0 }, { 10, 0, 0, 0.5, 0, 0, 0, 0 }, { 10, 0, 5, 0.5, 0, 0, 0, 0 },
	{ 10, 0, 10, 5, 0, 0, 0, 0 }, { 0, 0, 30, 5, 0, 0, 0, 0 } },
	edges = { { 0, 1, 5, {}, 0, {}, 0 }, { 1, 2, 5, {}, 0, {}, 0 }, { 2, 3, 5, {}, 0, {}, 0 }, { 3, 4, 5, {}, 0, {}, 0 },
		{ 0, 5, 30, {}, 0, {}, 0 }, { 5, 4, 22, {}, 0, {}, 0 } }, zones = {} })
local mesh = nz:GetMesh()
local at = {}
for i, p in ipairs(mesh.Points) do at[p.X .. ',' .. p.Z] = i end
local a, b, c, d, e, round = at['0,0'], at['5,0'], at['10,0'], at['10,5'], at['10,10'], at['0,30']
local function way(from, to, now)
	local route = nz:Route(mesh, from, to, nil, nil, nil, flow:Costs(mesh, now))
	for _, p in ipairs(route) do if p == round then return 'round' end end
	return 'gangway'
end
local function bot(from, to) return { m_Player = { soldier = {} }, _FollowWayPoints = { { EdgeFrom = from, EdgeTo = to } } } end
assert(way(a, e, 0) == 'gangway' and way(e, a, 0) == 'gangway' and flow:Costs(mesh, 0) == nil, 'no jam, no rule')
assert(flow:Report(mesh, { EdgeFrom = a, EdgeTo = round }, {}, 0) == nil and flow:Report(mesh, {}, {}, 0) == nil, 'open ground')
-- two go a to e, one comes the other way and reports it: the two win
local bots = { bot(b, c), bot(c, d), bot(d, c), { m_Player = {} } }
assert(flow:Report(mesh, bots[3]._FollowWayPoints[1], bots, 10) == '2 bots one way, 1 the other')
assert(flow:Report(mesh, bots[1]._FollowWayPoints[1], bots, 11) == nil, 'decided already')
assert(way(a, e, 12) == 'gangway' and way(e, a, 12) == 'round', 'one-way, round the bend too')
assert(flow:IsAgainst(mesh, { EdgeFrom = d, EdgeTo = c }, 12) and not flow:IsAgainst(mesh, { EdgeFrom = b, EdgeTo = c }, 12))
assert(not flow:IsAgainst(mesh, { EdgeFrom = a, EdgeTo = round }, 12) and not flow:IsAgainst(mesh, {}, 12))
assert(nz:Route(mesh, d, a, nil, nil, nil, flow:Costs(mesh, 12))[2] == e, 'who is in it turns round')
-- somebody who only stands in it
local out = flow:WayOut(mesh, c, 12)
assert(#out == 2 and out[1] == d and out[2] == e, 'steps out with the flow')
assert(flow:WayOut(mesh, a, 12) == nil and flow:WayOut(mesh, round, 12) == nil, 'nobody in the open')
-- over after a minute
assert(way(e, a, 71) == 'gangway' and flow:Costs(mesh, 71) == nil and flow:WayOut(mesh, c, 71) == nil)
print('PASS: a jam makes a narrow passage one-way: majority, bend, way round, stepping out, end')
