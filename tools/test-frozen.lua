-- Deterministic test for the frozen-member check: a bot holding a route that does not move 1.5 m in 45 s is
-- REPORTED once per spot and never killed; one that moves, one without points, one in a vehicle is left alone.
--   tools/lua54 tools/test-frozen.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
function class(p_Name)
	local c = {}
	c.__index = c
	return setmetatable(c, { __call = function(cls, ...) local o = setmetatable({}, cls); if o.__init then o:__init(...) end; return o end })
end
local logged = {}
Logger = function() return { Write = function(_, l) logged[#logged + 1] = l end, Warning = function() end, Error = function() end } end
local dispatched = {}
Events = { Subscribe = function() end, Dispatch = function(_, p_Name, ...) dispatched[#dispatched + 1] = { p_Name, ... } end }
NetEvents = Events
UpdatePass = { UpdatePass_PostFrame = 1 }
BotMoveSpeeds = { Sprint = 4, Normal = 3 }
VehicleTypes, VehicleTerrains, VehicleData = { LightVehicle = 1 }, { Land = 1 }, {}
VehicleIconType = { Tank = 14, IFV = 7 }
TeamId = { Team1 = 1, Team2 = 2 }
Vec3 = function(x, y, z)
	return { x = x, y = y, z = z,
		Distance = function(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2) end,
		Clone = function(a) return Vec3(a.x, a.y, a.z) end }
end
package.preload['BotManager'] = function() return { GetBots = function() return {} end } end
package.preload['BotSpawner'] = function() return {} end
package.preload['__shared/Utilities'] = function() return { GetTime = function() return 0 end } end
package.preload['PluginManager'] = function() return { AddHook = function() end, Register = function() end } end
package.preload['Vehicles'] = function() return {} end
package.preload['NavZones'] = function() return {} end
g_CommanderExecutor, g_SquadLeaderAI, g_CommanderAI = {}, {}, {}
dofile(HERE .. '/ext/Server/SquadLeaderAI.lua')

local function bot(p_Name, p_X, p_Z, p_Points)
	local s_Soldier = { worldTransform = { trans = Vec3(p_X, 0, p_Z) } }
	local b = { m_Player = { id = #logged + 1, name = p_Name, soldier = s_Soldier, controlledControllable = s_Soldier, controlledEntryId = -1, teamId = 1, squadId = 1 },
		_FollowWayPoints = p_Points, Killed = nil }
	b.Kill = function(self, p_Reason) self.Killed = p_Reason end
	b.IsInactive = function() return false end
	return b
end
local ai = setmetatable({ m_Squads = {} }, SquadLeaderAI)
local state = { Team = 1, Squad = 1, Following = {} }
local far = { { Position = Vec3(100, 0, 100) } }
local frozen = bot('frozen', 10, 10, far)
local walker = bot('walker', 10, 10, far)
local idle = bot('idle', 10, 10, {})
local rider = bot('rider', 10, 10, far); rider.m_Player.controlledControllable = { vehicle = true }
local all = { frozen, walker, idle, rider }
for t = 0, 60, 5 do
	walker.m_Player.soldier.worldTransform.trans = Vec3(10 + t, 0, 10)
	ai:_Frozen(state, all, t)
end
assert(frozen.Killed == nil, 'never killed')
local function reports(name) local c = 0; for _, l in ipairs(logged) do if l:find(name .. ' frozen at', 1, true) then c = c + 1 end end; return c end
assert(reports('frozen') == 1, 'the bot that never moved is reported once: ' .. reports('frozen'))
assert(walker.Killed == nil and idle.Killed == nil and rider.Killed == nil, 'moving, idle and riding bots are left alone')
assert(logged[#logged]:find('frozen at %(10,0,10%) for %d+ s with 1 way%-points'), logged[#logged])
assert(dispatched[1] and dispatched[1][1] == 'RMCommander:SquadReport' and dispatched[1][4] == 'frozen', 'reported to the commander')
-- a bot that moves 1 m and stops again is still frozen (the anchor only moves on 1.5 m)
local creeper = bot('creeper', 0, 0, far)
for t = 0, 60, 5 do
	creeper.m_Player.soldier.worldTransform.trans = Vec3(t % 2, 0, 0)
	ai:_Frozen(state, { creeper }, t)
end
assert(creeper.Killed == nil and reports('creeper') == 1, 'a metre of jitter does not count as moving')
-- within the hold time nothing happens, and the anchor resets once the bot is near its point
local late = bot('late', 0, 0, far)
for t = 0, 40, 5 do ai:_Frozen(state, { late }, t) end
assert(late.Killed == nil, 'not yet')
late._FollowWayPoints = { { Position = Vec3(1, 0, 1) } }
ai:_Frozen(state, { late }, 45)
assert(late._FrozenAnchor == nil and late.Killed == nil, 'near its point: no route pending')
-- a bot standing in a firefight is not frozen
local fighter = bot('fighter', 0, 0, far); fighter._ShootPlayer = { name = 'enemy' }
for t = 0, 60, 5 do ai:_Frozen(state, { fighter }, t) end
assert(fighter.Killed == nil and fighter._FrozenAnchor == nil, 'shooting bots are left alone')
-- a frozen FOLLOWER is first routed to its leader over the mesh; only a second 45 s respawns it
local walked = {}
g_CommanderExecutor = { RouteBot = function(_, b, t) return { { Position = t } } end, CommandBot = function(_, b, tag, pts) walked[#walked + 1] = { b.m_Player.name, tag }; b._FollowWayPoints = pts end }
local lead = bot('lead', 300, 0, {})
local follower = bot('follower', 0, 0, far); follower._FollowTargetPlayer = lead.m_Player
for t = 0, 50, 5 do ai:_Frozen(state, { follower }, t, lead) end
assert(follower.Killed == nil and #walked == 1 and walked[1][2] == 'catchup' and follower._FollowTargetPlayer == nil, 'routed to the leader first')
for t = 55, 100, 5 do ai:_Frozen(state, { follower }, t, lead) end
assert(follower.Killed == nil and reports('follower') == 1, 'still frozen after the catch-up route: reported, not killed')
print('PASS: frozen member reported once and never killed, followers routed first, moving/idle/riding/fighting left alone')
