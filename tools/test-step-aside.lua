-- Bots that wait in front of a vehicle of their team step out of its way.  tools/lua54 tools/test-step-aside.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
local now, statuses = 0, {}
function class(_) local c = {}; c.__index = c; return c end
Logger = function() return { Write = function() end, Error = function(_, m) error(m) end } end
Events = { Subscribe = function() end, Dispatch = function(_, n, id, s, note) if n == 'FunBots:CommandStatus' then statuses[id] = { s, note } end end }
BotMoveSpeeds = { NoMovement = 0, SlowCrouch = 2, Normal = 3, Sprint = 4 }
RayCastFlags = { DontCheckWater = 1, DontCheckCharacter = 2, DontCheckRagdoll = 4 }
function Vec3(x, y, z) return { x = x, y = y, z = z, Clone = function(a) return Vec3(a.x, a.y, a.z) end,
	Distance = function(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2) end } end
-- a street along z, 10 m wide, its middle at x 0
local mesh = { Points = { { X = 0, Y = 0, Z = 0, Clearance = 5 } } }
package.loaded.NavZones = { GetMesh = function() return mesh end, Closest = function() return 1 end }
local function bot(id)
	local b = { m_Player = { id = id, teamId = 1, squadId = 1, soldier = { worldTransform = { trans = Vec3(0, 0, 0) } } }, _FollowWayPoints = {} }
	b.IsInactive = function() return false end
	b.ShootAt = function(self, p) self._ShootPlayer = p return true end
	b.AbortAttack = function(self) self._ShootPlayer = false end
	return setmetatable(b, { __index = function() return function() end end })
end
local bots = {}
package.loaded.BotManager = { GetBotById = function(_, id) return bots[id] end, GetBots = function() return bots end }
package.loaded['__shared/Utilities'] = { GetTime = function() return now end }
for _, name in ipairs({ 'Vehicles', 'PluginManager', 'NavRoutes', 'NodeCollection', 'PathSwitcher', 'Debug/DebugBridge' }) do package.loaded[name] = {} end
Config, Registry, Debug = {}, { BOT = {} }, { Server = {} }
g_BotCommands = {}
package.loaded.JamFlow = { Costs = function() end, Report = function() end, IsAgainst = function() return false end }
VehicleTypes = { NoVehicle = 0, IFV = 3 }
package.loaded.Vehicles.FindOutVehicleType = function(_, p) return p.Vehicle or 0 end
package.loaded.VehicleCommands = setmetatable({}, { __index = function() return function() end end })
dofile(HERE .. '/ext/Server/BotCommands.lua')
local c = setmetatable({ m_VehicleCheckFailed = true, m_NextUpdate = 0, m_Commands = {}, m_CoverTaken = {}, m_Fire = {} }, BotCommands)
local driver = bot(1)
local car = { transform = { trans = Vec3(0, 0, -6), forward = Vec3(0, 0, 1) } }
local function at(p_Id, p_X, p_Z, p_Team)
	local b = bot(p_Id); b.m_Player.teamId, b._RemoteWalk = p_Team or 1, {}
	b.m_Player.attachedControllable, b._CommandFollow = nil, nil
	b.m_Player.soldier.worldTransform.trans = Vec3(p_X, 0, p_Z)
	return setmetatable(b, nil)
end
local right, left, beside, far, enemy, walker = at(2, 1, 0), at(3, -1, 0), at(4, 3.5, 0), at(5, 0, 20), at(6, 0, 0, 2), at(7, 0, 0)
walker._FollowWayPoints = { {} }
for _, b in ipairs({ driver, right, left, beside, far, enemy, walker }) do bots[#bots + 1] = b end
c:_StepAside(driver, car)
assert(math.abs(right._FollowWayPoints[1].Position.x - 4) < 0.01 and math.abs(left._FollowWayPoints[1].Position.x + 4) < 0.01, 'each to his side')
assert(#beside._FollowWayPoints == 0 and #far._FollowWayPoints == 0 and #enemy._FollowWayPoints == 0 and #walker._FollowWayPoints == 1, 'nobody else')
-- a wall 1 m to the right: to the left
mesh.Points[1].X, mesh.Points[1].Clearance, right._FollowWayPoints = -3, 4, {}
c:_StepAside(driver, car)
assert(math.abs(right._FollowWayPoints[1].Position.x + 4) < 0.01, 'the side with the room')
print('PASS: waiting bots step out of the way of a vehicle')
