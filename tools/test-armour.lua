-- Deterministic tests for the armour crews: the commander's key plan (who crews what), the stand-off route cut,
-- the Crewman kit for armour squads, and the claim / release events. Run with a Lua 5.4 runner (vu-devenv):
--   tools/lua54 tools/test-armour.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'

function class(p_Name)
	local c = {}
	c.__index = c
	return setmetatable(c, { __call = function(cls, ...) local o = setmetatable({}, cls); if o.__init then o:__init(...) end; return o end })
end
Logger = function() return { Write = function() end, Warning = function() end, Error = function() end } end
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
local bots = {}
package.preload['BotManager'] = function() return { GetBotById = function(_, p_Id) return bots[p_Id] end, GetBots = function() return {} end } end
package.preload['__shared/Utilities'] = function() return { GetTime = function() return 0 end } end
package.preload['PluginManager'] = function() return { AddHook = function() end, Register = function() end } end
package.preload['Vehicles'] = function() return { GetVehicleByEntity = function() return nil end, GetVehicleNameOfEntity = function(_, e) return e.name end } end
package.preload['NavZones'] = function() return {} end
g_CommanderExecutor, g_SquadLeaderAI, g_CommanderAI = {}, {}, {}
dofile(HERE .. '/ext/Server/SquadLeaderAI.lua')
dofile(HERE .. '/ext/Server/CommanderAI.lua')

-- ─── the commander's key plan ───
local plan = CommanderAI._ArmourPlan
local keys = { { name = 'LAV25', squad = 0, icon = 7 }, { name = 'M1A2 Abrams', squad = 0, icon = 14 } }
-- too few squads: nobody crews (infantry must remain)
assert(next(plan(keys, { 1, 2 }, nil)) == nil, 'two squads: no armour')
-- three squads: the last one takes the tank (tanks first), only one crew per team
local p = plan(keys, { 1, 2, 3 }, nil)
assert(p[3] == 'M1A2 Abrams' and p[1] == nil and p[2] == nil, 'last squad crews the tank')
-- the logistics squad (last) is skipped: the one before it crews
p = plan(keys, { 1, 2, 3, 4 }, 4)
assert(p[3] == 'M1A2 Abrams' and p[4] == nil, 'logistics squad keeps its job')
-- five squads: two crews, the tank to the last squad and the IFV to the one before it
p = plan(keys, { 1, 2, 3, 4, 5 }, nil)
assert(p[5] == 'M1A2 Abrams' and p[4] == 'LAV25' and p[3] == nil, 'two crews from five squads')
-- with logistics on the last squad the crews move one down
p = plan(keys, { 1, 2, 3, 4, 5 }, 5)
assert(p[4] == 'M1A2 Abrams' and p[3] == 'LAV25' and p[5] == nil)
-- a squad already holding a key keeps it (sticky), and the free tank is not handed out on top of it
p = plan({ { name = 'LAV25', squad = 2, icon = 7 }, { name = 'M1A2 Abrams', squad = 0, icon = 14 } }, { 1, 2, 3 }, nil)
assert(p[2] == 'LAV25' and p[3] == nil, 'holder keeps its key, cap of one crew')
-- a key held by a squad that no longer exists (a human squad): free keys go to our squads
p = plan({ { name = 'LAV25', squad = 7, icon = 7 }, { name = 'M1A2 Abrams', squad = 0, icon = 14 } }, { 1, 2, 3 }, nil)
assert(p[3] == 'M1A2 Abrams' and p[7] == nil, 'foreign holder ignored')
-- no keys at all (a map without armour): no crews
assert(next(plan({}, { 1, 2, 3 }, nil)) == nil)
-- numbers arriving as floats (cross-mod) still match
p = plan({ { name = 'T90', squad = 0.0, icon = 14.0 } }, { 1, 2, 3 }, nil)
assert(p[3] == 'T90', 'float fields')

-- ─── the stand-off cut ───
local standoff = SquadLeaderAI._Standoff
local function pt(x, z) return { Position = Vec3(x, 0, z), SpeedMode = 3 } end
local target = Vec3(400, 0, 0)
local pts, reach = standoff({ pt(0, 0), pt(100, 0), pt(200, 0), pt(300, 0), pt(350, 0), pt(400, 0) }, target)
assert(#pts == 3 and reach.x == 200, 'stops before the 110 m circle: ' .. #pts .. ' ' .. tostring(reach and reach.x))
-- the first point always stays (a route that starts inside the circle still has a point to hold at)
pts, reach = standoff({ pt(380, 0), pt(400, 0) }, target)
assert(#pts == 1 and reach.x == 380)
-- a custom stand-off
pts = standoff({ pt(0, 0), pt(100, 0), pt(200, 0) }, target, 250.0)
assert(#pts == 2)
-- empty route: nothing to cut, no reach
pts, reach = standoff({}, target)
assert(#pts == 0 and reach == nil)

-- ─── Crewman kit for an armour squad, claim and release events ───
local ai = setmetatable({ m_Squads = {}, m_Results = {}, m_Next = 0 }, SquadLeaderAI)
local leader = { m_Player = { id = 11, teamId = 1, squadId = 3, isSquadLeader = true, name = 'lead' } }
local mate = { m_Player = { id = 12, teamId = 1, squadId = 3, isSquadLeader = false, name = 'mate' } }
bots[11], bots[12] = leader, mate
assert(ai:KitFor(leader) == 'SquadLeader' and ai:KitFor(mate) == 'Medic' or ai:KitFor(mate) == 'Rifleman')
ai:SetObjective(1, 3, { kind = 'attack', x = 100, y = 0, z = 0, ref = 'Hotel', armour = 'M1A2 Abrams' })
local state = ai.m_Squads['1:3']
assert(state.Armour ~= nil and state.Armour.Name == 'M1A2 Abrams' and state.Armour.Claimed == false)
assert(ai:KitFor(leader) == 'Crewman' and ai:KitFor(mate) == 'Crewman', 'armour squad wears Crewman')
-- RM's claim result flips the state
ai:OnVehicleSquadResult(11.0, 'claim', true, 'key for M1A2 Abrams, squad type TANK')
assert(state.Armour.Claimed == true)
-- the same vehicle with a new target keeps the claim; a mounted crew re-routes instead of dismounting
state.Ride = { Armour = true, Stage = 'overwatch', Commands = {} }
ai:SetObjective(1, 3, { kind = 'attack', x = 500, y = 0, z = 0, ref = 'Market', armour = 'M1A2 Abrams' })
assert(state.Armour.Claimed == true and state.Ride.Stage == 'reroute', 'reroute on a new target')
-- back to infantry: the key is released through RM and the crew dismounts
state.LeaderId = 11
dispatched = {}
ai:SetObjective(1, 3, { kind = 'defend', x = 500, y = 0, z = 0, ref = 'Market' })
assert(state.Armour == nil and state.Ride.Stage == 'dismount')
assert(dispatched[1] and dispatched[1][1] == 'RMCommander:ReleaseVehicle' and dispatched[1][2] == 11, 'release dispatched')
assert(ai:KitFor(leader) == 'SquadLeader')
-- a different vehicle name starts a fresh claim
ai:SetObjective(1, 3, { kind = 'attack', x = 500, y = 0, z = 0, ref = 'Market', armour = 'LAV25' })
assert(ai.m_Squads['1:3'].Armour.Name == 'LAV25' and ai.m_Squads['1:3'].Armour.Claimed == false)
print('PASS: armour key plan, stand-off cut, Crewman kit, claim/reroute/release')
