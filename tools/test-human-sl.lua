-- Deterministic test for human squad leaders: a squad led by a human takes that human's SL markers (RealityMod
-- MarkerType); no marker = the bots follow the human; the commander AI never assigns it; no bot is promoted over
-- the human; the same marker twice changes nothing; when the human leaves, the squad goes back to the AI.
--   tools/lua54 tools/test-human-sl.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
function class(p_Name)
	local c = {}
	c.__index = c
	return setmetatable(c, { __call = function(cls, ...) local o = setmetatable({}, cls); if o.__init then o:__init(...) end; return o end })
end
local logged = {}
Logger = function() return { Write = function(_, l) logged[#logged + 1] = l end, Warning = function() end, Error = function(_, l) error(l) end } end
local subscribed = {}
Events = { Subscribe = function(_, name, obj, fn) subscribed[name] = function(...) return fn(obj, ...) end end, Dispatch = function() end }
NetEvents = Events
UpdatePass = { UpdatePass_PostFrame = 1 }
BotMoveSpeeds = { Sprint = 4, Normal = 3, SlowCrouch = 1 }
VehicleTypes, VehicleTerrains, VehicleData = { LightVehicle = 1 }, { Land = 1 }, {}
VehicleIconType = { Tank = 14, IFV = 7 }
TeamId = { Team1 = 1, Team2 = 2 }
WeaponTypes = { Rocket = 9, MissileLand = 10, Assault = 1 }
RayCastFlags = { DontCheckWater = 1, DontCheckCharacter = 2, DontCheckRagdoll = 4 }
MathUtils = { GetRandomInt = function() return 1 end }
local function V(x, y, z)
	return { x = x, y = y, z = z,
		Distance = function(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2) end,
		Clone = function(a) return V(a.x, a.y, a.z) end }
end
Vec3 = V
-- ground at y 10 everywhere
RaycastManager = { CollisionRaycast = function(_, a, b) if a.x == b.x and a.z == b.z then return { { position = V(a.x, 10, a.z) } } end return {} end }
local human = { id = 50, name = 'Human', teamId = 1, squadId = 2, isSquadLeader = true, soldier = { worldTransform = { trans = V(0, 10, 0) } } }
local players = { human }
PlayerManager = { GetPlayers = function() return players end }
local bots = {}
local function bot(id, x)
	local b = { m_Player = { id = id, name = 'b' .. id, teamId = 1, squadId = 2, isSquadLeader = false, soldier = { worldTransform = { trans = V(x, 10, 0) } },
		SetSquadLeader = function(self, v) self.isSquadLeader = v end },
		_FollowWayPoints = {} }
	b.IsInactive = function() return false end
	b.AbortAttack = function() end
	bots[#bots + 1] = b
	players[#players + 1] = b.m_Player
	return b
end
local function move(b, x, z) b.m_Player.soldier.worldTransform.trans = V(x, 10, z or 0) end
local b1, b2, b3 = bot(1, 2), bot(2, 3), bot(3, 4)
package.preload['BotManager'] = function() return { GetBots = function() return bots end, GetBotById = function() end,
	SetupBotFollowing = function(_, b, p) b._FollowTargetPlayer = p end } end
package.preload['BotSpawner'] = function() return {} end
package.preload['__shared/Utilities'] = function() return { GetTime = function() return 0 end,
	isBot = function(_, p) return p.id ~= 50 end } end
package.preload['PluginManager'] = function() return { AddHook = function() end, Register = function() end } end
package.preload['Vehicles'] = function() return {} end
package.preload['NavZones'] = function() return { GetMesh = function() return nil end } end
local walked = {}
g_CommanderExecutor = { RouteBot = function(_, b, t) return { { Position = t } } end,
	CommandBot = function(_, b, tag, pts) walked[#walked + 1] = { bot = b, tag = tag, at = pts[1] and pts[1].Position }
		b._FollowWayPoints = pts; b._RemoteWalk = { CommandId = 'sl:' .. tag } end }
g_SquadLeaderAI, g_CommanderAI = {}, { Kits = function() return {} end }
dofile(HERE .. '/ext/Server/SquadLeaderAI.lua')
local ai = SquadLeaderAI()
g_SquadLeaderAI = ai
local function last(b) for i = #walked, 1, -1 do if walked[i].bot == b then return walked[i] end end end
local t = 0
local function tick() t = t + 1; ai.m_Next = 0; package.loaded['__shared/Utilities'].GetTime = function() return t end; ai:OnEngineUpdate(0.5) end

-- the commander AI's assignments do not reach a human-led squad
assert(ai:IsHumanLed(1, 2) and ai:IsHumanLed(1.0, 2.0), 'human-led, also with float ids')
assert(not ai:IsHumanLed(1, 3), 'another squad is not')
-- no marker: every bot follows the human, and no bot is made squad leader
tick()
for _, b in ipairs(bots) do
	assert(b._FollowTargetPlayer == human, b.m_Player.name .. ' follows the human')
	assert(not b.m_Player.isSquadLeader, 'no bot promoted over the human')
end
-- Move marker: the bots walk to spots around it, then hold
subscribed['RMCommander:SLOrder'](1.0, 2.0, 3.0, 100.0, 50.0, 50.0)
tick()
for _, b in ipairs(bots) do
	local w = last(b)
	assert(w.tag == 'moveup' and math.abs(w.at.x - 100) <= 5.01 and math.abs(w.at.z - 50) <= 5.01 and w.at.y == 10, 'walks to the marker: ' .. w.tag)
	assert(b._FollowTargetPlayer == nil, 'stops following')
end
assert(last(b1).at.x ~= last(b2).at.x or last(b1).at.z ~= last(b2).at.z, 'spread, not stacked')
local n = #walked
subscribed['RMCommander:SLOrder'](1, 2, 3, 100.4, 50.2, 50) -- RealityMod sends every marker twice
tick()
assert(#walked == n, 'the same marker again: no new walks')
for _, b in ipairs(bots) do local w = last(b); move(b, w.at.x, w.at.z) end
tick()
for _, b in ipairs(bots) do assert(last(b).tag == 'sl-move', 'arrived: holds, got ' .. last(b).tag) end
-- Attack marker: assault, firing on the move
subscribed['RMCommander:SLOrder'](1, 2, 1, 200, 50, 50)
tick()
for _, b in ipairs(bots) do assert(last(b).tag == 'assault', 'attack = assault') end
-- marker deleted: back on the squad leader
subscribed['RMCommander:SLOrder'](1, 2, 0, 0, 0, 50)
tick()
for _, b in ipairs(bots) do assert(b._FollowTargetPlayer == human, 'follows again') end
-- the human leaves the squad: the squad is the AI's again, and a bot may lead
human.squadId = 0
tick()
assert(not ai:IsHumanLed(1, 2))
local promoted = false
for _, b in ipairs(bots) do if b.m_Player.isSquadLeader then promoted = true end end
assert(promoted, 'a bot leads once no human does')
print('PASS: human SL: AI kept out, no bot promoted, follow without marker, move spreads and holds, repeated marker ignored, attack assaults, delete = follow, human gone = AI')
