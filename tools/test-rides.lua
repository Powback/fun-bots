-- Deterministic tests for the ride code: transport selection by name and the vehicle route (attachment,
-- part choice, progress, entry point, corners). Run with a Lua 5.4 runner (vu-devenv tools/lua54):
--   tools/lua54 tools/test-rides.lua        (luajit cannot parse the 5.3 operators these files use)
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'

-- VEXT environment stubs: enough to load the modules without the engine
function class(p_Name)
	local c = {}
	c.__index = c
	return setmetatable(c, { __call = function(cls, ...) local o = setmetatable({}, cls); if o.__init then o:__init(...) end; return o end })
end
Logger = function() return { Write = function() end, Warning = function() end, Error = function() end } end
Events = { Subscribe = function() end, Dispatch = function() end }
NetEvents = Events
UpdatePass = { UpdatePass_PostFrame = 1 }
BotMoveSpeeds = { Sprint = 4, Normal = 3 }
VehicleTypes, VehicleTerrains, VehicleData = { LightVehicle = 1 }, { Land = 1 }, {}
Vec3 = function(x, y, z)
	return { x = x, y = y, z = z,
		Distance = function(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2) end,
		Clone = function(a) return Vec3(a.x, a.y, a.z) end }
end
package.preload['BotManager'] = function() return {} end
package.preload['BotSpawner'] = function() return {} end
package.preload['__shared/Utilities'] = function() return { GetTime = function() return 0 end } end
package.preload['PluginManager'] = function() return {} end
package.preload['Vehicles'] = function() return { GetVehicleByEntity = function() return nil end, GetVehicleNameOfEntity = function(_, e) return e.name end } end

-- the vehicle mesh: three points on a line, the last in another part; routes are the pair, corners one bend
local MESH = { Points = { { X = 0, Y = 160, Z = 0 }, { X = 200, Y = 160, Z = 0 }, { X = 400, Y = 160, Z = 0 }, { X = 140, Y = 160, Z = 0 } }, Part = { 1, 1, 2, 1 } }
local nav = {
	GetVehicleMesh = function() return MESH end,
	Closest = function(_, mesh, pos, _, range)
		local best, bd = nil, (range or math.huge) ^ 2
		for i, p in ipairs(mesh.Points) do
			local d = (p.X - pos.x) ^ 2 + (p.Z - pos.z) ^ 2
			if d <= bd then best, bd = i, d end
		end
		return best
	end,
	Route = function(_, _, a, b) return { a, b } end,
	VehicleClassBit = function() return nil end,
	ClassParts = function(_, mesh) return mesh.Part end,
	PointsAround = function(_, mesh, pos, range)
		local out = {}
		for i, p in ipairs(mesh.Points) do if (p.X - pos.x) ^ 2 + (p.Z - pos.z) ^ 2 <= range * range then out[#out + 1] = i end end
		return out
	end,
	Positions = function(_, mesh, route) local b = mesh.Points[route[#route]]; return { { Position = Vec3(-10, 160, 0) }, { Position = Vec3(b.X, b.Y, b.Z) } } end,
}
package.preload['NavZones'] = function() return nav end
g_CommanderExecutor, g_SquadLeaderAI = {}, {} -- skip the constructors
dofile(HERE .. '/ext/Server/CommanderExecutor.lua')
dofile(HERE .. '/ext/Server/SquadLeaderAI.lua')
local executor = setmetatable({}, CommanderExecutor)

-- transport names: RealityMod's transports yes, armour and air no
local isT = SquadLeaderAI._IsTransportName
assert(isT('Vehicles/HumveeArmored/HumveeArmored') and isT('Vehicles/GAZ-3937_Vodnik/GAZ-3937_Vodnik') and isT('Vehicles/MTVR/MTVR_Transport'))
assert(not isT('Vehicles/LAV25/LAV25') and not isT('Vehicles/T90/T90') and not isT('Vehicles/M1A2/M1A2') and not isT('Vehicles/BTR90/BTR90'))
assert(not isT('Vehicles/AH1Z/AH1Z') and not isT(nil) and not isT(''))

local function bot(x, z, y, driver)
	local vehicle = { transform = { trans = Vec3(x, y or 160, z), forward = Vec3(0, 0, 1) } }
	return { m_Player = { soldier = {}, controlledControllable = vehicle, controlledEntryId = driver == false and 1 or 0 }, m_RouteSeed = 1 }
end
-- not the driver
local pts, why = executor:RouteVehicle(bot(2, 0, nil, false), Vec3(380, 160, 0)); assert(pts == nil and why == 'not the vehicle driver')
-- too far from drivable ground
pts, why = executor:RouteVehicle(bot(2, 40), Vec3(380, 160, 0)); assert(pts == nil and why:find('no drivable ground within 25 m'))
-- on another level
pts, why = executor:RouteVehicle(bot(2, 0, 170), Vec3(380, 160, 0)); assert(pts == nil and why:find('another level'))
-- the target lies in the other part: the route ends at the part's closest point, with the corner kept and
-- no entry point (the vehicle is already on the mesh)
local reach, note
pts, reach, note = executor:RouteVehicle(bot(2, 0), Vec3(380, 160, 0))
assert(pts and #pts == 2 and pts[1].Position.x == -10 and pts[2].Position.x == 200 and reach.x == 200, 'corner preserved, end in own part')
assert(note:find('198 m of driving ends 180 m from the objective'), note)
-- entry point prepended when the vehicle sits a few metres off the mesh
pts = executor:RouteVehicle(bot(0, 12), Vec3(380, 160, 0))
assert(pts and #pts == 3 and pts[1].Position.x == 0 and pts[1].Position.z == 0 and pts[2].Position.x == -10)
-- insufficient progress: from x=150 the drivable ground (entered at 140, ending at 200) gets only 50 m closer
pts, why = executor:RouteVehicle(bot(150, 0), Vec3(380, 160, 0)); assert(pts == nil and why:find('only 50 m closer'), why)
-- the first point must be reachable in a straight line: the point 10 m ahead of the nose is behind a wall (a
-- security booth, attempt 58), the one 10 m to the side is clear and is taken
RayCastFlags = RayCastFlags or { DontCheckWater = 1, DontCheckCharacter = 2, DontCheckRagdoll = 4 }
RaycastManager = { CollisionRaycast = function(_, a, b) if b.x == 0 and b.z == 0 then return { { position = b } } end return {} end }
MESH.Points[5] = { X = 20, Y = 160, Z = -10 }
MESH.Part[5] = 1
pts = executor:RouteVehicle(bot(10, -10), Vec3(380, 160, 0))
assert(pts and pts[1].Position.x == 20 and pts[1].Position.z == -10, 'blocked point ahead skipped for the clear one: ' .. tostring(pts and pts[1].Position.x))
-- every candidate blocked: the closest point, as before
RaycastManager = { CollisionRaycast = function(_, a, b) return { { position = b } } end }
pts = executor:RouteVehicle(bot(10, -10), Vec3(380, 160, 0))
assert(pts and pts[1].Position.x == 20, 'all blocked: the closest point, as before')
RaycastManager = nil
MESH.Points[5], MESH.Part[5] = nil, nil
-- the wreck costs work on a fresh SquadLeaderAI (attempt 60: m_Wrecks declared after WreckDanger was a nil global and
-- every vehicle route raised; 12397 caught errors, no ride rolled)
assert(SquadLeaderAI.WreckDanger(nil, MESH) == nil, 'no wrecks: no danger table')
-- narrow passages: the first vehicle claims the narrow edge ahead, the second parks its route and waits, then drives
-- on once the first is past (claim released) or its claim went stale
do
	local commands = {}
	g_CommanderExecutor.CommandBot = function(_, b, tag, pts) commands[#commands + 1] = { b = b, tag = tag, n = #pts }; b._FollowWayPoints = pts; b._RemoteWalk = { CommandId = 'sl:' .. tag } end
	local function route() return { { Position = Vec3(0, 0, 10) }, { Position = Vec3(0, 0, 20), Narrow = 7 }, { Position = Vec3(0, 0, 40), Narrow = 7 }, { Position = Vec3(0, 0, 60) } } end
	local va, vb = { instanceId = 1 }, { instanceId = 2 }
	local la = { m_Player = { id = 1 }, _FollowWayPoints = route() }
	local lb = { m_Player = { id = 2 }, _FollowWayPoints = route() }
	local ra, rb = { Commands = {} }, { Commands = {} }
	local st = { Team = 2, Squad = 1 }
	local ai = setmetatable({}, SquadLeaderAI)
	assert(ai:_NarrowPassage(st, ra, la, va, Vec3(0, 0, 0), 100) == false, 'first vehicle claims and drives')
	assert(ai:_NarrowPassage(st, rb, lb, vb, Vec3(0, 0, 5), 100.5) == true, 'second vehicle waits')
	assert(rb.Held ~= nil and #rb.Held == 4 and commands[#commands].tag == 'wait', 'route parked')
	-- the first drives past the narrow edge: its points ahead no longer carry it, the claim is released
	la._FollowWayPoints = { { Position = Vec3(0, 0, 60) } }
	ai:_NarrowPassage(st, ra, la, va, Vec3(0, 0, 50), 110)
	assert(ai:_NarrowPassage(st, rb, lb, vb, Vec3(0, 0, 5), 110.5) == false, 'free: the second drives on')
	assert(rb.Held == nil and commands[#commands].tag == 'ride' and commands[#commands].n == 4, 'parked route resumed')
	-- a claim nobody refreshes lapses: vehicle 1 approaches again, vehicle 2 holds; 6 s later vehicle 1 may go
	ai:_NarrowPassage(st, rb, lb, vb, Vec3(0, 0, 8), 119.9) -- vehicle 2 refreshes its claim
	assert(ai:_NarrowPassage(st, ra, { m_Player = { id = 1 }, _FollowWayPoints = route() }, va, Vec3(0, 0, 0), 120) == true, 'held by 2 now')
	assert(ai:_NarrowPassage(st, ra, { m_Player = { id = 1 }, _FollowWayPoints = route() }, va, Vec3(0, 0, 0), 126.6) == false, 'stale claim lapses')
end
print('PASS: transport names, vehicle route attachment/part/progress/entry/corners, first point on a clear line, wreck costs, narrow passages')
