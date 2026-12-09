-- Deterministic test for the anti-tank hunt: a squad's launcher bot goes for enemy armour its team has seen, to a
-- firing spot 70-130 m from it with a clear line; nobody hunts unseen armour; the hunt ends when the armour is gone.
--   tools/lua54 tools/test-at-hunt.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
function class(p_Name)
	local c = {}
	c.__index = c
	return setmetatable(c, { __call = function(cls, ...) local o = setmetatable({}, cls); if o.__init then o:__init(...) end; return o end })
end
local logged = {}
Logger = function() return { Write = function(_, l) logged[#logged + 1] = l end, Warning = function() end, Error = function() end } end
Events = { Subscribe = function() end, Dispatch = function() end }
NetEvents = Events
UpdatePass = { UpdatePass_PostFrame = 1 }
BotMoveSpeeds = { Sprint = 4, Normal = 3 }
VehicleTypes, VehicleTerrains, VehicleData = { LightVehicle = 1 }, { Land = 1 }, {}
VehicleIconType = { Tank = 14, IFV = 7 }
TeamId = { Team1 = 1, Team2 = 2 }
WeaponTypes = { Rocket = 9, MissileLand = 10, Assault = 1 }
RayCastFlags = { DontCheckWater = 1, DontCheckCharacter = 2, DontCheckRagdoll = 4 }
local function V(x, y, z)
	return { x = x, y = y, z = z,
		Distance = function(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2) end,
		Clone = function(a) return V(a.x, a.y, a.z) end }
end
Vec3 = V
local blocked = false -- a wall between everything and the tank
RaycastManager = { CollisionRaycast = function(_, a, b) if blocked then return { { position = V((a.x + b.x) / 2, a.y, (a.z + b.z) / 2) } } end return {} end }
local tankAlive = true
local tank = { instanceId = 77, transform = { trans = V(300, 0, 0) },
	GetPlayerInEntry = function() return tankAlive and { teamId = 2 } or nil end }
EntityManager = { GetIterator = function() local done = false
	return { Next = function() if done then return nil end done = true return tank end } end }
ControllableEntity = function(e) return e end
local bots = {}
local function bot(id, x, gadget)
	local b = { m_Player = { id = id, name = 'b' .. id, teamId = 1, squadId = 1, soldier = { worldTransform = { trans = V(x, 0, 0) } } },
		m_PrimaryGadget = gadget, _FollowWayPoints = {} }
	b.IsInactive = function() return false end
	bots[#bots + 1] = b
	return b
end
local leader = bot(1, 0, nil)
local hunter = bot(2, 5, { type = 9, name = 'SMAW' })
package.preload['BotManager'] = function() return { GetBots = function(_, t) return t == 1 and bots or {} end, GetBotById = function() end } end
package.preload['BotSpawner'] = function() return {} end
package.preload['__shared/Utilities'] = function() return { GetTime = function() return 0 end } end
package.preload['PluginManager'] = function() return { AddHook = function() end, Register = function() end } end
package.preload['Vehicles'] = function() return { GetVehicleNameOfEntity = function() return 'T90' end } end
-- the walk mesh: points every 10 m along x from 0 to 300
local mesh = { Points = {} }
for i = 0, 30 do mesh.Points[#mesh.Points + 1] = { Position = V(i * 10, 0, 0) } end
package.preload['NavZones'] = function() return {
	GetMesh = function() return mesh end,
	PointsAround = function(_, m, pos, range) local r = {} for i, p in ipairs(m.Points) do if p.Position:Distance(pos) <= range then r[#r + 1] = i end end return r end,
} end
local walked = {}
g_CommanderExecutor = { RouteBot = function(_, b, t) return { { Position = t } } end, CommandBot = function(_, b, tag, pts) walked[#walked + 1] = { b, tag, pts[1] and pts[1].Position } end }
g_SquadLeaderAI, g_CommanderAI = {}, {}
dofile(HERE .. '/ext/Server/SquadLeaderAI.lua')
local ai = setmetatable({ m_Squads = {} }, SquadLeaderAI)
local state = { Team = 1, Squad = 1, Following = {} }

-- unseen armour (a wall in between): no hunt
blocked = true
ai:_AntiTank(state, leader, bots, 0)
assert(state.Hunt == nil, 'armour nobody sees is not hunted')
-- seen: the launcher bot goes, to a spot 70-130 m from the tank nearest to it (x 170 or 180)
blocked = false
ai:_AntiTank(state, leader, bots, 10)
assert(state.Hunt and state.Hunt.Bot == hunter, 'the launcher bot hunts')
local spot = walked[#walked][3]
assert(walked[#walked][1] == hunter and walked[#walked][2] == 'at-hunt' and spot.x >= 170 and spot.x <= 230, 'firing spot ' .. tostring(spot and spot.x))
-- the armour drives off and is not seen again: after the memory the hunt ends
tankAlive = false
ai:_AntiTank(state, leader, bots, 15)
assert(state.Hunt ~= nil, 'remembered for a while')
ai:_AntiTank(state, leader, bots, 60)
local ended = false
for _, l in ipairs(logged) do if l:find('AT hunt by b2 ends') then ended = true end end
assert(state.Hunt == nil and ended, 'the hunt ends once the armour is forgotten')
print('PASS: AT hunt: unseen armour ignored, launcher bot sent to a firing spot 70-130 m out, hunt ends when the armour is gone')
