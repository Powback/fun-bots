-- The vehicle kinds of FunBots:Command (enter, exit, drive) through the real VehicleCommands against a fake engine.
-- tools/lua54 tools/test-vehicle-commands.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
function class(_) local c = {}; c.__index = c; return setmetatable(c, { __call = function(cls) return setmetatable({}, cls) end }) end
Logger = function() return { Write = function() end } end
VehicleTypes, VehicleTerrains, VehicleData = { LightVehicle = 1, Tank = 2, IFV = 3 }, { Land = 1 }, {}
function Vec3(x, y, z) return { x = x, y = y, z = z, Clone = function(a) return Vec3(a.x, a.y, a.z) end,
	Distance = function(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2) end } end
local entities = {}
EntityManager = { GetIterator = function() local i = 0; return { Next = function() i = i + 1; return entities[i] end } end }
ControllableEntity = function(e) return e end
PhysicsEntity = function(e) return { velocity = e.velocity or Vec3(0, 0, 0) } end
package.loaded.NavZones = { PointsAround = function(_, _, p) return { math.floor(p.x) } end }
package.loaded.Vehicles = { GetVehicleNameOfEntity = function(_, e) return e.name end,
	GetVehicleByEntity = function(_, e) return { Type = e.name == 'T90' and 2 or 1 } end, IsVehicleType = function(_, d, t) return d.Type == t end }
local vc = dofile(HERE .. '/ext/Server/VehicleCommands.lua')
local statuses, route, routes = {}, nil, 0
vc:Init({
	Command = function(b, id, points) b.Carried, b._FollowWayPoints = id, points end,
	Carries = function(b, id) return b.Carried == id end,
	Status = function(id, s, note) statuses[id] = { s, note } end,
	Route = function(_, target) routes = routes + 1; if route == nil then return nil, 'no route' end return route(), Vec3(target.x - 5, 0, 0), 'note' end,
})
local function vehicle(id, x, name)
	local v = { instanceId = id, name = name, transform = { trans = Vec3(x, 0, 0) }, seats = {} }
	entities[#entities + 1] = v
	return v
end
local function bot(id, x)
	local b = { m_Player = { id = id, name = 'b' .. id, controlledEntryId = 0 }, _FollowWayPoints = {} }
	b.m_Player.soldier = { worldTransform = { trans = Vec3(x, 0, 0) } }
	b.m_Player.controlledControllable = b.m_Player.soldier
	b._EnterVehicleEntity = function(self, v)
		for seat = 0, 1 do
			if v.seats[seat] == nil then
				v.seats[seat] = self
				self.m_Player.controlledControllable, self.m_Player.controlledEntryId = v, seat
				return 0
			end
		end
		return -1
	end
	b.ExitVehicle = function(self) self.Exiting = true end
	return b
end
local function start(id, b, command, now) return vc:Start(command, id, b, now or 0) end
local truck, a, b, c, far = vehicle(7, 0, 'RM_Truck'), bot(1, 1), bot(2, 2), bot(3, 3), bot(4, 50)
start('e1', a, { kind = 'enter', vehicle = 7.0 })
assert(statuses.e1[1] == 'done' and statuses.e1[2] == 'seat 0' and VehicleData.RM_Truck ~= nil, "a mod's own truck: known now, driver's seat")
start('e2', b, { kind = 'enter', vehicle = 7 })
start('e3', c, { kind = 'enter', vehicle = 7 })
start('e4', far, { kind = 'enter', vehicle = 7 })
start('e5', far, { kind = 'enter', vehicle = 8 })
assert(statuses.e2[2] == 'seat 1' and statuses.e3[1] == 'failed' and statuses.e4[2]:find('50 m') and statuses.e5[2] == 'no such vehicle')
local heli = vehicle(9, 0, 'AH1Z'); heli.name = 'AH1Z'
start('e6', c, { kind = 'enter', vehicle = 9 })
assert(statuses.e6[1] == 'failed' and VehicleData.AH1Z == nil, 'no generic transport entry for a helicopter')
-- drive: only the driver, only with a route; arrives at the end of the drivable ground
start('d0', b, { kind = 'drive', x = 200, y = 0, z = 0 })
assert(statuses.d0[2] == 'not a driver')
start('d1', a, { kind = 'drive', x = 200, y = 0, z = 0 })
assert(statuses.d1[1] == 'failed' and statuses.d1[2] == 'no route')
route = function() return { { Position = Vec3(100, 0, 0) }, { Position = Vec3(195, 0, 0) } } end
start('d2', a, { kind = 'drive', x = 200, y = 0, z = 0 })
assert(statuses.d2[1] == 'executing' and #a._FollowWayPoints == 2 and a._VehicleWaitTimer == 0)
truck.transform.trans = Vec3(90, 0, 0); vc:Update(30)
assert(statuses.d2[1] == 'executing')
truck.transform.trans = Vec3(190, 0, 0); a._FollowWayPoints = { a._FollowWayPoints[2] }; vc:Update(50)
assert(statuses.d2[1] == 'done' and #a._FollowWayPoints == 0, 'arrived, stands')
-- with near: already done that far from the point
truck.transform.trans = Vec3(0, 0, 0)
start('d2n', a, { kind = 'drive', x = 200, y = 0, z = 0, near = 110 }, 60)
truck.transform.trans = Vec3(80, 0, 0); vc:Update(61)
assert(statuses.d2n[1] == 'executing')
truck.transform.trans = Vec3(92, 0, 0); vc:Update(62)
assert(statuses.d2n[1] == 'done' and #a._FollowWayPoints == 0, 'stands off')
-- stuck: moving to and fro is no progress; two new routes, then failed and the vehicle is a wreck to drive around
truck.transform.trans = Vec3(0, 0, 0); routes = 0
start('d3', a, { kind = 'drive', x = 200, y = 0, z = 0 }, 100)
truck.transform.trans = Vec3(10, 0, 0); vc:Update(101)
for t = 102, 260 do truck.transform.trans = Vec3(10 + t % 2, 0, 0); vc:Update(t) end
assert(statuses.d3[1] == 'failed' and statuses.d3[2]:find('stuck at') and routes == 3, tostring(statuses.d3[2]) .. routes)
local danger = vc:WreckDanger({})
assert(danger and (danger[10] or danger[11]) >= 500)
truck.transform.trans = Vec3(40, 0, 0)
danger = vc:WreckDanger({})
assert((danger[10] or danger[11]) == 60 and danger[40] == nil, 'moved: no wreck any more, but a place to keep away from')
vc.m_StuckAt = {}
-- a vehicle that stands where the road is narrow costs the others a way round, not the vehicle itself and not on open
-- ground, and not one that drives or a beacon
local points = { [40] = { Clearance = 3.0, Y = 0 } }
truck.entryCount = 4
assert(vc:WreckDanger({ Points = points }) ~= nil and vc:WreckDanger({ Points = points })[40] == 60, 'parked in a narrow place')
assert(vc:WreckDanger({ Points = points }, truck) == nil, 'not for itself')
points[40].Clearance = 12.0
assert(vc:WreckDanger({ Points = points }) == nil, 'room to pass')
points[40].Clearance, truck.velocity = 3.0, Vec3(5, 0, 0)
assert(vc:WreckDanger({ Points = points }) == nil, 'it drives')
truck.velocity, truck.entryCount = nil, 1
assert(#vc:Standing() == 0, 'a beacon is no vehicle')
truck.entryCount = nil
-- armour goes round tight and steep ground, a transport does not mind
local ground = { Points = { { X = 0, Y = 0, Z = 0, Clearance = 9 }, { X = 10, Y = 0, Z = 0, Clearance = 2.5 }, { X = 20, Y = 0, Z = 0, Clearance = 9 }, { X = 30, Y = 5, Z = 0, Clearance = 9 } },
	Neighbours = { { { To = 2 } }, { { To = 1 }, { To = 3 } }, { { To = 2 }, { To = 4 } }, { { To = 3 } } } }
local costs = vc:WreckDanger(ground, { instanceId = 99, name = 'T90' })
assert(costs[1] == nil and costs[2] == 40 and costs[3] == 40 and costs[4] == 40, 'a tank')
assert(vc:WreckDanger(ground, { instanceId = 98, name = 'Jeep' }) == nil, 'a jeep')
-- a road too narrow for a tank costs it a detour, not where a wide one runs between the same points
local roads = { Neighbours = { { { To = 2, Clearance = 1.6 }, { To = 3, Clearance = 4.0 }, { To = 3, Clearance = 1.6 } }, { { To = 1, Clearance = 1.6 } }, { { To = 1 } } } }
costs = vc:TankRoads(roads, { instanceId = 99, name = 'T90' })
assert(costs[1][2] == 120 and costs[2][1] == 120 and costs[1][3] == nil and costs[3] == nil, 'narrow roads')
assert(vc:TankRoads(roads, { instanceId = 98, name = 'Jeep' }) == nil, 'a jeep fits')
-- stuck at a barrier, or often in a guessed gap: vehicles that would go through keep away from both its ends from then on
local rail = { Points = { [10] = { X = 10, Y = 0, Z = 0, Clearance = 9 }, [40] = { X = 40, Y = 0, Z = 0, Clearance = 9 } },
	Neighbours = { [10] = { { To = 40, Unsure = 1, Mask = 6 } }, [40] = { { To = 10, Unsure = 1, Mask = 6 } } } }
vc.m_StuckAt, vc.m_StuckTimes = { Vec3(10, 0, 0) }, {}
costs = vc:WreckDanger(rail, { instanceId = 99, name = 'T90' })
assert(costs[10] == 1060 and costs[40] == 1000, 'both ends of the barrier: ' .. tostring(costs[10]) .. ' ' .. tostring(costs[40]))
costs = vc:WreckDanger(rail, { instanceId = 98, name = 'Jeep' })
assert(costs[10] == 60 and costs[40] == nil, 'a transport does not go through it anyway')
rail.Neighbours = { [10] = { { To = 40, Unsure = 3 } }, [40] = { { To = 10, Unsure = 3 } } }
assert(vc:WreckDanger(rail, { instanceId = 98, name = 'Jeep' })[40] == nil, 'a guessed gap: once is no proof')
vc.m_StuckTimes = { 3 }
assert(vc:WreckDanger(rail, { instanceId = 98, name = 'Jeep' })[40] == 1000, 'three times is')
vc.m_StuckTimes = {}
rail.Neighbours[10][1].Unsure, rail.Neighbours[40][1].Unsure = nil, nil
assert(vc:WreckDanger(rail, { instanceId = 99, name = 'T90' })[40] == nil, 'no barrier there')
vc.m_StuckAt = {}
-- a narrow passage: the second vehicle parks its route behind the claim and drives on once the first is through
local jeep, d = vehicle(8, 0, 'RM_Truck'), bot(5, 1)
start('e7', d, { kind = 'enter', vehicle = 8 })
route = function() return { { Position = Vec3(60, 0, 0), Narrow = '1:2' }, { Position = Vec3(195, 0, 0) } } end
start('d4', a, { kind = 'drive', x = 200, y = 0, z = 0 }, 300)
vc:Update(300)
jeep.transform.trans = Vec3(35, 0, 0)
start('d5', d, { kind = 'drive', x = 200, y = 0, z = 0 }, 301)
vc:Update(301)
assert(#d._FollowWayPoints + #a._FollowWayPoints == 2, 'one of them waits')
assert(#d._FollowWayPoints == 0, 'the later one')
a._FollowWayPoints = { a._FollowWayPoints[2] }; truck.transform.trans = Vec3(80, 0, 0)
vc:Update(302); vc:Update(302.25)
assert(#d._FollowWayPoints == 2 and statuses.d5[1] == 'executing', 'free: on with the parked route')
-- another order takes the driver: the drive ends without touching it
a.Carried = 'x'; vc:Update(303)
assert(statuses.d4[1] == 'failed' and a.Carried == 'x')
start('x1', b, { kind = 'exit' })
assert(b.Exiting and statuses.x1[1] == 'done')
assert(vc:Start({ kind = 'move' }, 'm', b, 0) == false, 'not a vehicle kind')
print("PASS: enter (seat, range, a mod's own truck), drive (route, arrival, stuck -> reroute -> wreck), narrow passage, exit")
