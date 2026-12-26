-- Deterministic tests for BotCommands:RouteVehicle, the vehicle route (attachment, part choice, progress, entry
-- point, corners). Run with a Lua 5.4 runner (vu-devenv tools/lua54):
--   tools/lua54 tools/test-vehicle-route.lua       (luajit cannot parse the 5.3 operators these files use)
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
package.preload['PluginManager'] = function() return { CallHook = function() return nil end, Register = function() end } end
package.preload['NavRoutes'] = function() return {} end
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
g_BotCommands = {} -- skip the constructor
package.loaded.JamFlow = { Costs = function() end, Report = function() end, IsAgainst = function() return false end }
package.loaded.VehicleCommands = setmetatable({}, { __index = function() return function() end end })
dofile(HERE .. '/ext/Server/BotCommands.lua')
local executor = setmetatable({}, BotCommands)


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
-- the clear one lies behind a barrier it got stuck at: another start, if there is one
package.loaded.VehicleCommands.WreckDanger = function() return { [5] = 1000 } end
pts = executor:RouteVehicle(bot(10, -10), Vec3(380, 160, 0))
assert(pts and pts[1].Position.x ~= 20, 'not from the far side of the barrier')
package.loaded.VehicleCommands.WreckDanger = nil
-- the clear one is a scrap with a guessed gap as its only way: not from there
MESH.Neighbours = { { { To = 4 } }, { { To = 4 } }, {}, { { To = 1 }, { To = 2 } }, { { To = 1, Unsure = 3 } } }
pts = executor:RouteVehicle(bot(4, -6), Vec3(380, 160, 0))
assert(pts and pts[1].Position.x ~= 20, 'not from a scrap behind a guessed gap')
MESH.Neighbours[5][2] = { To = 4 }
pts = executor:RouteVehicle(bot(4, -6), Vec3(380, 160, 0))
assert(pts and pts[1].Position.x == 20, 'a road leads there')
MESH.Neighbours = nil
-- every candidate blocked: the closest point, as before
RaycastManager = { CollisionRaycast = function(_, a, b) return { { position = b } } end }
pts = executor:RouteVehicle(bot(10, -10), Vec3(380, 160, 0))
assert(pts and pts[1].Position.x == 20, 'all blocked: the closest point, as before')
RaycastManager = nil
-- left there, a vehicle ends where others get past: not in the passage nearest to the objective, not where one stands
MESH = { Points = { { X = 0, Y = 160, Z = 0, Clearance = 9 }, { X = 200, Y = 160, Z = 0, Clearance = 2 }, { X = 192, Y = 160, Z = 0, Clearance = 7 }, { X = 180, Y = 160, Z = 0, Clearance = 7 } },
	Part = { 1, 1, 1, 1 } }
local standing = {}
package.loaded.VehicleCommands.Standing = function() return standing end
assert(select(2, executor:RouteVehicle(bot(2, 0), Vec3(380, 160, 0))).x == 200, 'on its way: as near as it gets')
assert(select(2, executor:RouteVehicle(bot(2, 0), Vec3(380, 160, 0), true)).x == 192, 'parks beside the passage')
standing = { Vec3(193, 160, 0) }
assert(select(2, executor:RouteVehicle(bot(2, 0), Vec3(380, 160, 0), true)).x == 180, 'parks beside the other one')
-- a one-way connection keeps it from the nearest point: the nearest one it really gets to
nav.Route = function(_, _, a, b) return b ~= 2 and { a, b } or nil end
nav.Reach = function() return { 1, nil, nil, 1 } end
assert(select(2, executor:RouteVehicle(bot(2, 0), Vec3(380, 160, 0))).x == 180, 'as near as the one-way roads let it')
print('PASS: vehicle route attachment/part/progress/entry/corners, first point on a clear line')
