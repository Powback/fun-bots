-- Deterministic tests for the remote drive (VehicleMovement:_UpdateRemoteDrive): passing points, skipping a near
-- off-nose first point, backing up when stalled or when the point is behind. Lua 5.4 runner (vu-devenv):
--   tools/lua54 tools/test-remote-drive.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'

function class(p_Name)
	local c = {}
	c.__index = c
	return setmetatable(c, { __call = function(cls, ...) local o = setmetatable({}, cls); if o.__init then o:__init(...) end; return o end })
end
Logger = function() return { Write = function() end, Warning = function() end, Error = function() end } end
Events = { Subscribe = function() end, Dispatch = function() end }
Hooks = { Install = function() end }
NetEvents = Events
BotMoveSpeeds = { NoMovement = 0, VerySlowProne = 1, SlowCrouch = 2, Normal = 3, Sprint = 4, Backwards = -1 }
BotMoveModes = { Standstill = 0, Paths = 2, Mimic = 3, Mirror = 4, ReviveC4 = 5 }
BotActionFlags, VehicleTypes, VehicleTerrains, VehicleAttackModes = {}, {}, {}, {}
EntryInputActionEnum, CharacterPoseType, Config, Registry, Debug = {}, {}, {}, { BOT = {}, VEHICLES = {}, COMMON = {} }, { Vars = {}, Server = { BOT = false } }
Vec3 = function(x, y, z) return { x = x, y = y, z = z } end
local NOW = 100.0
SharedUtils = { GetTime = function() return NOW end }
Utilities = { GetTime = function() return NOW end }
local players = {}
PlayerManager = { GetPlayers = function() return players end }
local velocity = { x = 0, y = 0, z = 0 }
PhysicsEntity = function() return { velocity = velocity } end
local noseHits = {}
local drop = false -- a ray straight down: is there ground?
RaycastManager = { CollisionRaycast = function(_, a, c)
	if a.x == c.x and a.z == c.z then return drop and {} or { { position = c } } end
	return noseHits
end }
RayCastFlags = { DontCheckWater = 1, DontCheckCharacter = 2, DontCheckRagdoll = 4 }
for _, m in ipairs({ 'Vehicles', 'NodeCollection', '__shared/Utilities', 'PathSwitcher', 'BotManager', 'GameDirector', 'Globals', 'NavZones', 'PluginManager' }) do
	package.preload[m] = function() return setmetatable({}, { __index = function() return function() end end }) end
end
g_GameDirector, g_BotStates, g_BotCommands = {}, { States = {} }, {}
dofile(HERE .. '/ext/Server/Bot/VehicleMovement.lua')
local vm = setmetatable({}, VehicleMovement)

local function pt(x, z) return { Position = Vec3(x, 0, z), SpeedMode = BotMoveSpeeds.Normal } end
local function bot(points, forward)
	return { m_Player = { controlledControllable = { transform = { trans = Vec3(0, 0, 0), forward = forward or Vec3(0, 0, 1) } } },
		_FollowWayPoints = points, _RemoteWalk = {}, m_ActiveMoveMode = BotMoveModes.Standstill }
end

-- 1. a point within reach is passed, the next becomes the target
local b = bot({ pt(0, 2), pt(0, 30), pt(0, 60) })
vm:_UpdateRemoteDrive(b)
assert(#b._FollowWayPoints == 2 and b._TargetPoint.Position.z == 30 and b.m_ActiveSpeedValue == BotMoveSpeeds.Normal)
assert(b.m_ActiveMoveMode == BotMoveModes.Paths, 'a remote-driven bot leaves Standstill, else it gets no throttle')

-- 2. a near first point 74 degrees off the nose with the next one ahead: skipped
b = bot({ pt(4.8, 1.4), pt(5, 40), pt(5, 80) }) -- 5 m away, dot 0.28; next: dot ~1
vm:_UpdateRemoteDrive(b)
assert(b._TargetPoint.Position.z == 40, 'skipped the off-nose near point: ' .. tostring(b._TargetPoint.Position.z))
-- ...but not when the straight line to the next point is blocked: that first point is a corner round an obstacle
RayCastFlags = RayCastFlags or { DontCheckWater = 1, DontCheckCharacter = 2, DontCheckRagdoll = 4 }
local savedRaycast = RaycastManager
RaycastManager = { CollisionRaycast = function(_, a, c) return { { position = c } } end }
b = bot({ pt(4.8, 1.4), pt(5, 40), pt(5, 80) })
vm:_UpdateRemoteDrive(b)
assert(b._TargetPoint.Position.z == 1.4, 'the corner is kept when the line past it is blocked: ' .. tostring(b._TargetPoint.Position.z))
RaycastManager = savedRaycast
-- but not when the next point is no better (a hairpin route): the first point stays
b = bot({ pt(4.8, 1.4), pt(9.6, 2.8) })
vm:_UpdateRemoteDrive(b)
assert(b._TargetPoint.Position.x == 4.8)
-- and never the last point
b = bot({ pt(4.8, 1.4) })
vm:_UpdateRemoteDrive(b)
assert(b._TargetPoint ~= nil and #b._FollowWayPoints == 1)

-- 3. stalled against something with the throttle on: after 3 s it backs up for 4 s, then drives again
b = bot({ pt(0, 30), pt(0, 60) })
velocity = { x = 0, y = 0, z = 0.2 }
NOW = 100.0; vm:_UpdateRemoteDrive(b); assert(b.m_ActiveSpeedValue == BotMoveSpeeds.Normal and b._RemoteStallSince == 100.0)
NOW = 102.0; vm:_UpdateRemoteDrive(b); assert(b.m_ActiveSpeedValue == BotMoveSpeeds.Normal, 'still trying at 2 s')
NOW = 103.5; vm:_UpdateRemoteDrive(b); assert(b.m_ActiveSpeedValue == BotMoveSpeeds.Backwards and b._RemoteReversals == 1, 'backs up after 3 s')
velocity = { x = 0, y = 0, z = -2.0 }
NOW = 107.0; vm:_UpdateRemoteDrive(b); assert(b.m_ActiveSpeedValue == BotMoveSpeeds.Backwards, 'full reverse when the point is ahead')
NOW = 107.6; vm:_UpdateRemoteDrive(b); assert(b.m_ActiveSpeedValue == BotMoveSpeeds.Normal and b._RemoteReverseUntil == nil, 'forward again after 4 s')
-- armour changes gear first: it backs up longer before it gives up
local vehicles = package.loaded.Vehicles
rawset(vehicles, 'IsVehicleType', function(_, data) return data == 'tank' end)
b = bot({ pt(0, 30), pt(0, 60) }); b.m_ActiveVehicle = 'tank'; velocity = { x = 0, y = 0, z = 0.1 }
NOW = 140.0; vm:_UpdateRemoteDrive(b); NOW = 143.5; vm:_UpdateRemoteDrive(b); NOW = 145.5; vm:_UpdateRemoteDrive(b)
assert(b.m_ActiveSpeedValue == BotMoveSpeeds.Backwards, 'a tank at 2 s: still backing up')
NOW = 147.5; vm:_UpdateRemoteDrive(b); assert(b.m_ActiveSpeedValue == BotMoveSpeeds.Normal)
rawset(vehicles, 'IsVehicleType', nil)
-- something behind it: not backing against it for the whole 4 s
b = bot({ pt(0, 30), pt(0, 60) }); velocity = { x = 0, y = 0, z = 0.1 }
NOW = 150.0; vm:_UpdateRemoteDrive(b); NOW = 153.5; vm:_UpdateRemoteDrive(b)
assert(b.m_ActiveSpeedValue == BotMoveSpeeds.Backwards)
NOW = 155.5; vm:_UpdateRemoteDrive(b); assert(b.m_ActiveSpeedValue == BotMoveSpeeds.Normal, 'cannot back up: forward again')
-- moving again clears the stall and the count
velocity = { x = 0, y = 0, z = 5.0 }
NOW = 158.0; vm:_UpdateRemoteDrive(b); assert(b._RemoteStallSince == nil and b._RemoteReversals == 0)
-- never off a ramp: the ground falls away behind it, so it goes on forward (backing up it would not come up again)
b = bot({ pt(0, 30), pt(0, 60) }); velocity = { x = 0, y = 0, z = 0.1 }
NOW = 160.0; vm:_UpdateRemoteDrive(b); drop = true; NOW = 163.5; vm:_UpdateRemoteDrive(b); drop = false
assert(b.m_ActiveSpeedValue == BotMoveSpeeds.Normal and b._RemoteReverseUntil == nil, 'no ground behind: not backed up')
-- nor over a teammate: it stands until he is gone
b = bot({ pt(0, 30), pt(0, 60) }); b.m_Player.teamId = 1
players = { { teamId = 1, id = 9, soldier = { worldTransform = { trans = Vec3(1, 0, -7) } } } }
NOW = 170.0; vm:_UpdateRemoteDrive(b); NOW = 173.5; vm:_UpdateRemoteDrive(b)
assert(b.m_ActiveSpeedValue == BotMoveSpeeds.Normal and b._RemoteSpeedCap == 0.0 and b._RemoteBehind == 'mate', 'a teammate behind: stands')
players = {}
NOW = 174.0; vm:_UpdateRemoteDrive(b); NOW = 177.5; vm:_UpdateRemoteDrive(b)
assert(b.m_ActiveSpeedValue == BotMoveSpeeds.Backwards, 'he is gone: backs up')
velocity = { x = 0, y = 0, z = 5.0 }
-- the way goes on beside the vehicle (86 degrees): it stops, backs up until that lies ahead, then drives
local c = bot({ pt(30, 2), pt(60, 2) })
NOW = 200.0; vm:_UpdateRemoteDrive(c); assert(c._RemoteSpeedCap == 0.0 and c._RemoteReverseUntil == nil, 'stops first')
velocity = { x = 0, y = 0, z = 0.3 }
NOW = 201.0; vm:_UpdateRemoteDrive(c)
assert(c.m_ActiveSpeedValue == BotMoveSpeeds.Backwards and c._RemoteReverseSteer == true, 'backs up to bring the way ahead')
c.m_Player.controlledControllable.transform.forward = Vec3(0.94, 0, 0.34) -- the nose came round
velocity = { x = -0.94, y = 0, z = -0.34 }
NOW = 202.5; vm:_UpdateRemoteDrive(c); assert(c.m_ActiveSpeedValue == BotMoveSpeeds.Normal and c._RemoteReverseUntil == nil, 'reverse ends once the way is ahead')
-- it steers for a place on the line ahead of it, not for the far point
local l = bot({ pt(0, 60) }); l._RemoteFrom = nil; velocity = { x = 0, y = 0, z = 5.0 }
vm:_UpdateRemoteDrive(l); assert(l._RemoteAim.z > 3.9 and l._RemoteAim.z < 10.1, 'aim ' .. l._RemoteAim.z)
-- a tight point missed by 1 m, the vehicle beyond it on the way to the next: passed; with a wall that near: not
local function missed(p_Clearance)
	local m = bot({ pt(1.0, -4), pt(1.0, 30) }); m._FollowWayPoints[1].Tight = true; m._FollowWayPoints[2].Clearance = p_Clearance
	vm:_UpdateRemoteDrive(m)
	return #m._FollowWayPoints
end
assert(missed(2.4) == 1, 'a missed point is passed when the vehicle is on the road beyond it')
local k = bot({ pt(3.5, -4), pt(3.5, 30) }); k._FollowWayPoints[1].Tight = true; k._FollowWayPoints[2].Clearance = 2.2
noseHits = { { position = Vec3(0, 0, 5) } }
vm:_UpdateRemoteDrive(k); assert(#k._FollowWayPoints == 2, 'beside the road: not passed')
noseHits = {}

-- 4. the point behind the vehicle while slow and the nose BLOCKED: backs up at once; with room ahead it turns forward
noseHits = { { position = Vec3(0, 0, 5) } }
b = bot({ pt(0, -20), pt(0, -60) })
velocity = { x = 0, y = 0, z = 0 }
NOW = 300.0; vm:_UpdateRemoteDrive(b); assert(b.m_ActiveSpeedValue == BotMoveSpeeds.Backwards)
-- a road too narrow for a U-turn: backs up as well
noseHits = {}
b = bot({ pt(0, -20), pt(0, -60) }); b._FollowWayPoints[1].Clearance = 3.0
NOW = 320.0; vm:_UpdateRemoteDrive(b); assert(b.m_ActiveSpeedValue == BotMoveSpeeds.Backwards, 'no room for a U-turn')
-- 5. the point behind but nothing ahead: a forward U-turn, no reverse
noseHits = {}
local e = bot({ pt(0, -20), pt(0, -60) }); e._FollowWayPoints[1].Clearance = 8.0; velocity = { x = 0, y = 0, z = 0.5 }
NOW = 400.0; vm:_UpdateRemoteDrive(e); assert(e.m_ActiveSpeedValue == BotMoveSpeeds.Normal and e._RemoteReverseUntil == nil, 'forward U-turn with room ahead')
-- 5b. a point on a narrow edge is reached only within 1.5 m: 3 m away it stays the target; a normal one is passed
local n1 = bot({ pt(0, 3), pt(0, 30) }); n1._FollowWayPoints[1].Narrow = '1:2'
vm:_UpdateRemoteDrive(n1); assert(n1._TargetPoint.Position.z == 3, 'narrow point at 3 m kept')
local n2 = bot({ pt(0, 3), pt(0, 30) })
vm:_UpdateRemoteDrive(n2); assert(n2._TargetPoint.Position.z == 30, 'normal point at 3 m passed')
-- 5c. a 90 degree corner 10 m ahead at 12 m/s: over the speed it can still brake to 6 m/s from (brakes); a straight road keeps the 14 m/s top speed
velocity = { x = 0, y = 0, z = 12.0 }
local c1 = bot({ pt(0, 10), pt(10, 10) }); vm:_UpdateRemoteDrive(c1)
assert(c1._RemoteSpeedCap < 10.0, 'corner cap ' .. tostring(c1._RemoteSpeedCap))
local c2 = bot({ pt(0, 10), pt(0, 40) }); vm:_UpdateRemoteDrive(c2)
assert(c2._RemoteSpeedCap == 14.0, 'straight: top speed ' .. tostring(c2._RemoteSpeedCap))
-- 5d. a teammate on foot 5 m ahead on the line: brake (cap 0); after 5 s creep at 2 m/s; an enemy there: no yield
velocity = { x = 0, y = 0, z = 6.0 }
local mate = { teamId = 1, soldier = { worldTransform = { trans = Vec3(0.5, 0, 5) } } }
players = { mate }
local y1 = bot({ pt(0, 30), pt(0, 60) }); y1.m_Player.teamId = 1
NOW = 700.0; vm:_UpdateRemoteDrive(y1); assert(y1._RemoteSpeedCap == 0.0, 'teammate ahead: brake, got ' .. tostring(y1._RemoteSpeedCap))
NOW = 706.0; vm:_UpdateRemoteDrive(y1); assert(y1._RemoteSpeedCap == 2.0, 'after 5 s: creep, got ' .. tostring(y1._RemoteSpeedCap))
-- a teammate right at the nose (3 m): no creeping, however long
velocity = { x = 0, y = 0, z = 1.0 }
mate.soldier.worldTransform.trans = Vec3(0.5, 0, 3)
local y3 = bot({ pt(0, 30), pt(0, 60) }); y3.m_Player.teamId = 1
NOW = 720.0; vm:_UpdateRemoteDrive(y3); NOW = 727.0; vm:_UpdateRemoteDrive(y3)
assert(y3._RemoteSpeedCap == 0.0, 'teammate at the nose: held, got ' .. tostring(y3._RemoteSpeedCap))
-- at 14 m/s a teammate 20 m ahead is inside the braking distance: brake
velocity = { x = 0, y = 0, z = 14.0 }
mate.soldier.worldTransform.trans = Vec3(0.5, 0, 20)
local y4 = bot({ pt(0, 60), pt(0, 90) }); y4.m_Player.teamId = 1
NOW = 730.0; vm:_UpdateRemoteDrive(y4); assert(y4._RemoteSpeedCap == 0.0, 'fast: teammate 20 m ahead, brake, got ' .. tostring(y4._RemoteSpeedCap))
-- behind a bend: beside the nose, on the route
mate.soldier.worldTransform.trans = Vec3(5, 0, 10); velocity = { x = 0, y = 0, z = 10.0 }
local y5 = bot({ pt(0, 10), pt(30, 10) }); y5.m_Player.teamId = 1
NOW = 740.0; vm:_UpdateRemoteDrive(y5); assert(y5._RemoteSpeedCap == 0.0, 'teammate behind the bend, got ' .. tostring(y5._RemoteSpeedCap))
-- runs across: 7 m beside the line now, on it when the vehicle comes; one who stands there is no reason to stop
mate.soldier.worldTransform.trans = Vec3(8, 0, 14)
local y6 = bot({ pt(0, 60), pt(0, 90) }); y6.m_Player.teamId = 1
NOW = 741.0; vm:_UpdateRemoteDrive(y6); assert(y6._RemoteSpeedCap > 0.0, 'beside the road: drives on')
mate.soldier.worldTransform.trans = Vec3(6.5, 0, 14)
NOW = 741.3; vm:_UpdateRemoteDrive(y6); assert(y6._RemoteSpeedCap == 0.0, 'runs onto the road: brakes')
velocity = { x = 0, y = 0, z = 6.0 }
mate.soldier.worldTransform.trans = Vec3(0.5, 0, 5)
mate.teamId = 2
local y2 = bot({ pt(0, 30), pt(0, 60) }); y2.m_Player.teamId = 1
NOW = 710.0; vm:_UpdateRemoteDrive(y2); assert(y2._RemoteSpeedCap == 14.0, 'enemy ahead: no yield')
players = {}
-- 5e. traffic: other MOVING vehicles in our lane ahead
local traffic = {}
EntityManager = { GetIterator = function() local i = 0; return { Next = function() i = i + 1; return traffic[i] end } end }
local realCE, realPE = ControllableEntity, PhysicsEntity
ControllableEntity = function(e) return e end
local function car(id, x, z, fx, fz, speed)
	return { instanceId = id, transform = { trans = Vec3(x, 0, z), forward = Vec3(fx, 0, fz) }, vel = { x = fx * speed, y = 0, z = fz * speed } }
end
PhysicsEntity = function(e) if e.vel then return { velocity = e.vel } end return realPE(e) end
velocity = { x = 0, y = 0, z = 8.0 }
local function driver(id) local d = bot({ pt(0, 60), pt(0, 90) }); d.m_Player.teamId = 1; d.m_Player.controlledControllable.instanceId = id; return d end
-- following a slower vehicle 10 m ahead: no faster than it
traffic = { car(50, 0, 10, 0, 1, 3.0) }
NOW = 800.0; local t1 = driver(10); vm:_UpdateRemoteDrive(t1); assert(math.abs(t1._RemoteSpeedCap - 2.5) < 1e-6, 'following: ' .. tostring(t1._RemoteSpeedCap))
-- closer than 7 m behind: stop
traffic = { car(50, 0, 5, 0, 1, 3.0) }
NOW = 801.0; local t2 = driver(10); vm:_UpdateRemoteDrive(t2); assert(t2._RemoteSpeedCap == 0.0, 'too close behind: stop')
-- head-on: the higher id gives way, the lower id passes slowly
traffic = { car(50, 0, 12, 0, -1, 6.0) }
NOW = 802.0; local t3 = driver(60); vm:_UpdateRemoteDrive(t3); assert(t3._RemoteSpeedCap == 0.0, 'head-on, higher id: yields')
NOW = 803.0; local t4 = driver(10); vm:_UpdateRemoteDrive(t4); assert(t4._RemoteSpeedCap == 4.0, 'head-on, lower id: passes slowly')
-- a parked vehicle in the lane is not traffic (routing and wrecks handle it)
traffic = { car(50, 0, 10, 0, -1, 0.0) }
NOW = 804.0; local t5 = driver(60); vm:_UpdateRemoteDrive(t5); assert(t5._RemoteSpeedCap == 14.0, 'parked: no traffic rule')
-- ...but driven round, when it is a vehicle and the road has the room: the aim moves beside it
assert(math.abs(t5._RemoteAim.x) < 0.01, 'one seat (a beacon): straight on')
traffic[1].entryCount = 4
NOW = 805.0; local p1 = driver(60); p1._FollowWayPoints[1].Clearance = 6.0; vm:_UpdateRemoteDrive(p1)
assert(math.abs(p1._RemoteAim.x) > 3.0 and math.abs(p1._RemoteAim.x) < 4.8, 'round it: ' .. p1._RemoteAim.x)
traffic = { car(50, 1.0, 10, 0, -1, 0.0) }; traffic[1].entryCount = 4
NOW = 806.0; local p2 = driver(60); p2._FollowWayPoints[1].Clearance = 6.0; vm:_UpdateRemoteDrive(p2)
assert(p2._RemoteAim.x < -2.0, 'past it on the wider side: ' .. p2._RemoteAim.x)
NOW = 807.0; local p3 = driver(60); p3._FollowWayPoints[1].Clearance = 2.2; vm:_UpdateRemoteDrive(p3)
assert(math.abs(p3._RemoteAim.x) < 0.01, 'no room: straight on')
traffic = {}; EntityManager = nil; ControllableEntity, PhysicsEntity = realCE, realPE
-- 5f. a bend of small turns 12 m ahead at 14 m/s: braked for, though the next point turns by 15 degrees only
velocity = { x = 0, y = 0, z = 14.0 }
local curve = { pt(0, 12) }
for i = 1, 6 do curve[#curve + 1] = pt(curve[#curve].Position.x + 3 * math.sin(math.rad(i * 15)), curve[#curve].Position.z + 3 * math.cos(math.rad(i * 15))) end
local v1 = bot(curve); vm:_UpdateRemoteDrive(v1); assert(v1._RemoteSpeedCap < 14.0, 'bend of small turns: ' .. v1._RemoteSpeedCap)
-- 6. circling a point 6 m to the side at 3 m/s (no skip: the next point is no better): passed after 6 s
noseHits = {}
local f = bot({ pt(6, 0), pt(12, -30) }); velocity = { x = 0, y = 0, z = 3.0 }
NOW = 500.0; vm:_UpdateRemoteDrive(f); assert(f._TargetPoint.Position.x == 6, 'still the near point')
NOW = 504.0; vm:_UpdateRemoteDrive(f); assert(f._TargetPoint.Position.x == 6, 'not yet at 4 s')
NOW = 507.0; vm:_UpdateRemoteDrive(f); assert(f._TargetPoint.Position.x == 12, 'circled for 7 s: passed, on to the next: ' .. tostring(f._TargetPoint.Position.x))
-- standing near a point is not circling
local g = bot({ pt(6, 0), pt(12, -30) }); velocity = { x = 0, y = 0, z = 0.2 }
NOW = 600.0; vm:_UpdateRemoteDrive(g); NOW = 608.0; vm:_UpdateRemoteDrive(g)
assert(g._TargetPoint.Position.x == 6, 'slow near a point is not circling')
-- held at speed 0: neither throttle nor brake, the brake is the reverse gear; rolling on: brake
do
	local s_Input = {}
	local h = bot({ pt(0, 30) })
	EntryInputActionEnum.EIAThrottle, EntryInputActionEnum.EIABrake, VehicleTerrains.Air = 1, 2, 2
	rawset(package.loaded.Vehicles, 'IsNotVehicleTerrain', function() return true end)
	h.m_Player.soldier = { pose = CharacterPoseType.CharacterPoseType_Stand }
	h._SetInput = function(_, k, v) s_Input[k] = v end
	h.m_ActiveMoveMode, h.m_ActiveSpeedValue, h._RemoteSpeedCap, h._RemoteSpeed, h._BrakeTimer, h._VehicleWaitTimer = 2, BotMoveSpeeds.Normal, 0.0, 0.01, 0, 0
	vm:UpdateSpeedOfMovementVehicle(0.05, h, false)
	assert(s_Input[1] == 0.0 and s_Input[2] == 0.0, 'held: stands')
	h._RemoteSpeed = 4.0; vm:UpdateSpeedOfMovementVehicle(0.05, h, false)
	assert(s_Input[1] == 0.0 and s_Input[2] == 1.0, 'rolling: brakes')
end
print('PASS: remote drive passes points, skips a near off-nose point, backs up when stalled or when the point is behind, drops a circled point, brakes for corners, yields to teammates on foot, keeps to traffic rules')
