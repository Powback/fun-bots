-- A mod's `move` with cover and manoeuvre options, and the `fire` command, through the real BotCommands.
-- tools/lua54 tools/test-command-cover.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
local now, statuses = 0, {}
function class(_) local c = {}; c.__index = c; return c end
Logger = function() return { Write = function() end, Error = function(_, m) error(m) end } end
Events = { Subscribe = function() end, Dispatch = function(_, n, id, s, note) if n == 'FunBots:CommandStatus' then statuses[id] = { s, note } end end }
BotMoveSpeeds = { NoMovement = 0, SlowCrouch = 2, Normal = 3, Sprint = 4 }
RayCastFlags = { DontCheckWater = 1, DontCheckCharacter = 2, DontCheckRagdoll = 4 }
function Vec3(x, y, z) return { x = x, y = y, z = z, Clone = function(a) return Vec3(a.x, a.y, a.z) end,
	Distance = function(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2) end } end
-- cover toward +x (bit 0): high at x 2, low at x 12, x 6 is walled off on the wrong side (bit 4)
local mesh = { Grid = {}, Points = { { X = 0, Y = 0, Z = 0 }, { X = 2, Y = 0, Z = 0, CoverHigh = 1 }, { X = 6, Y = 0, Z = 0, CoverHigh = 16 },
	{ X = 12, Y = 0, Z = 0, CoverLow = 1 } }, Part = { 1, 1, 1, 1 } }
package.loaded.NavZones = {
	GetMesh = function() return mesh end,
	PointsAround = function(_, m, p, r) local o = {} for i, q in ipairs(m.Points) do if math.abs(q.X - p.x) <= r then o[#o + 1] = i end end return o end,
	CoveredFrom = function(_, q, t, standing) local bit = t.x > q.X and 1 or 16
		return ((standing and (q.CoverHigh or 0) or ((q.CoverLow or 0) | (q.CoverHigh or 0))) & bit) ~= 0 end,
}
local enemy = { id = 9, soldier = {}, teamId = 2 }
PlayerManager = { GetPlayerById = function(_, id) return id == 9 and enemy or nil end }
local function bot(id)
	local b = { m_Player = { id = id, teamId = 1, squadId = 1, soldier = { worldTransform = { trans = Vec3(0, 0, 0) } } }, _FollowWayPoints = {} }
	b.IsInactive = function() return false end
	b.ShootAt = function(self, p) self._ShootPlayer = p return true end
	b.AbortAttack = function(self) self._ShootPlayer = false end
	return setmetatable(b, { __index = function() return function() end end })
end
local bots = { bot(1), bot(2), bot(3) }
for _, b in ipairs(bots) do b._ShootPlayer = false end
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
local function move(id, unit, extra)
	local cmd = { id = id, team = 1, targetKind = 'unit', targetId = unit, kind = 'move', x = 0, y = 0.1, z = 0, direct = true, quiet = true }
	for k, v in pairs(extra) do cmd[k] = v end
	c:_Start(cmd)
	return bots[unit]._FollowWayPoints, bots[unit]._RemoteWalk
end
local far = { x = 60, y = 0, z = 0 }
local points, walk = move('a1', 1, { cover = far, manoeuvre = true, pinned = true })
assert(points[1].Position.x == 2 and points[1].SpeedMode == BotMoveSpeeds.Sprint, 'to the high cover facing the enemy')
assert(walk.Manoeuvre and walk.MovePinned and walk.ManagedRoute, 'fires on the move, moves while pinned')
points = move('a2', 2, { cover = far })
assert(points[1].Position.x == 12 and points[1].SpeedMode == BotMoveSpeeds.SlowCrouch, 'a taken spot is left alone: low cover, crouched')
points, walk = move('a3', 3, {})
assert(points[1].Position.x == 0 and not walk.Manoeuvre and not walk.MovePinned, 'without options: the point itself')
-- another mod sends NaN or infinity: refused, the bot goes on with what it had
for i, l_Extra in ipairs({ { x = 0 / 0 }, { z = math.huge }, { y = 0 / 0 }, { cover = { x = 0 / 0, y = 0, z = 0 } } }) do
	points, walk = move('n' .. i, 3, l_Extra)
	assert(statuses['n' .. i][1] == 'failed' and walk.CommandId == 'cmda3' and points[1].Position.x == 0, 'no real position: refused')
end
-- covering fire: the bot keeps its movement command and lets go of the target when the time is up
c:_Start({ id = 'f1', team = 1, targetKind = 'unit', targetId = 1, kind = 'fire', at = 9.0, seconds = 5 })
assert(statuses.f1[1] == 'done' and bots[1]._ShootPlayer == enemy and bots[1]._RemoteWalk.CommandId == 'cmda1', 'fires, command kept')
c.m_Commands = {}
now = 4; c:OnBotManagerPreUpdate(0.1)
assert(bots[1]._ShootPlayer == enemy, 'still firing')
now = 6; c:OnBotManagerPreUpdate(0.1)
assert(bots[1]._ShootPlayer == false and next(c.m_Fire) == nil, 'over')
c:_Start({ id = 'f2', team = 1, targetKind = 'unit', targetId = 1, kind = 'fire', at = 8 })
assert(statuses.f2[1] == 'failed', 'nobody there to fire at')
-- at a vehicle: the bot lets go of the soldier it shoots at, and says why it cannot
local s_Aborted = false
bots[1]._ShootPlayer, bots[1].AbortAttack = { id = 77 }, function(self) s_Aborted = true; self._ShootPlayer = nil end
enemy.Vehicle = VehicleTypes.IFV
c:_Start({ id = 'f3', team = 1, targetKind = 'unit', targetId = 1, kind = 'fire', at = 9 })
assert(s_Aborted and statuses.f3[1] == 'done' and bots[1]._ShootPlayer == enemy, 'the vehicle is the target now')
bots[1].ShootAt = function() return false end
bots[1]._RocketCooldownTimer, bots[1]._DistanceToPlayer, bots[1].m_PrimaryGadget = 7.0, 90.0, { name = 'RPG7' }
c:_Start({ id = 'f4', team = 1, targetKind = 'unit', targetId = 1, kind = 'fire', at = 9 })
assert(statuses.f4[1] == 'failed' and statuses.f4[2]:find('90 m') and statuses.f4[2]:find('ready again in 7 s'), statuses.f4[2])
print('PASS: move to cover (facing the enemy, one bot per spot, low cover crouched), manoeuvre options, covering fire with an end')
