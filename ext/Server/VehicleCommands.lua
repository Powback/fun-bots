---@class VehicleCommands
---@overload fun():VehicleCommands
VehicleCommands = class('VehicleCommands')

-- The vehicle kinds of FunBots:Command (BotCommands), one bot each:
--   enter   { vehicle = the entity's instanceId }: take the first free seat (0, the driver, first). The bot has to
--           stand at the vehicle (ENTER_RANGE). 'done' with the seat, or 'failed'.
--   exit    get out. 'done'.
--   drive   { x, y, z, near }: the driver drives over the vehicle mesh to the drivable ground nearest to the point and
--           stands there; with near, already that many metres from the point (armour that fires from a distance). A driver without progress for DRIVE_STUCK routes again from where it is, DRIVE_REROUTES times.
--           'executing' with the route's length, then 'done' (arrived) or 'failed' (no route, stuck, lost the wheel).
-- On the way: one vehicle at a time through a narrow passage (two transports once met on a one-lane bridge), and
-- around vehicles left stuck on a road (every later one ran into them). A drive without near parks where others can pass.

---@type Logger
local m_Logger = Logger('VehicleCommands', true)
---@type NavZones
local m_NavZones = require('NavZones')
---@type Vehicles
local m_Vehicles = require('Vehicles')

local ENTER_RANGE = 9.0       -- metres from the vehicle's origin
local ARRIVED = 8.0           -- metres from the end of the drivable route
local DRIVE_STUCK = 25.0      -- seconds without progress along the route
local DRIVE_START = 40.0      -- ... of a vehicle that has not rolled yet on its first route
local DRIVE_MOVED = 5.0       -- metres: it rolled
local DRIVE_REROUTES = 2        -- then the squad gets out and walks: a minute of standing at most
local NARROW_CLAIM = 30.0     -- metres before a narrow edge its driver claims it
local NARROW_WAIT = 60.0      -- seconds behind a claimed one before routing again
local NARROW_STALE = 5.0      -- seconds without a refresh after which a claim is void
local WRECK_COST = 500.0      -- added per mesh point within WRECK_RADIUS of a vehicle left stuck
local WRECK_RADIUS = 8.0
local WRECK_MOVED = 10.0      -- metres: somebody moved it, a vehicle again
local STUCK_COST = 60.0       -- added per mesh point within STUCK_RADIUS of a place where a vehicle got stuck in this round
local STUCK_RADIUS = 9.0
local CLOSED_COST = 1000.0    -- added at both ends of a barrier or a guessed gap a vehicle got stuck at: there is no way through
local PARKED_COST = 60.0      -- added per mesh point within PARKED_RADIUS of a vehicle that stands
local PARKED_RADIUS = 6.0
local PARKED_ROOM = 8.0       -- metres to the next wall: there is room to pass it (VehicleMovement steers round it)
local ARMOUR_COST = 40.0      -- added for armour per mesh point that is tight or on a steep edge
local ARMOUR_ROOM = 3.0       -- metres to the next wall: a tank's own half length
local ARMOUR_SLOPE = 0.33     -- rise per metre
local TANK_ROOM = 2.0         -- metres beside the line: a tank is 3.7 m wide
local TANK_COST = 120.0       -- added for a tank per road with less than that
local ASIDE_EVERY = 1.5       -- seconds between two calls to the soldiers in the way
local PARKED_SPEED = 1.0      -- m/s: slower stands

local NO_TRANSPORT = { 'heli', 'jet', 'plane', 'chopper', 'f35', 'a10', 'su25', 'ka60', 'mi28', 'ah1', 'uh1', 'boat', 'rhib',
	'static', 'tow', 'kornet', 'mortar', 'aa' }

---@param p_Commands { Command: function, Carries: function, Status: function, Route: function, StepAside: function|nil } BotCommands' own helpers
function VehicleCommands:Init(p_Commands)
	self.m_Do = p_Commands
	self:OnLevelDestroy()
end

function VehicleCommands:OnLevelDestroy()
	self.m_Drives = {} -- command id -> drive
	self.m_Claims = {} -- narrow edge -> { Vehicle = instanceId, At = time }
	self.m_Wrecks = {} -- instanceId -> { Pos, Entity }
	self.m_StuckAt = {} -- Vec3[]: a ramp on XP1_001 stopped jeeps and tanks alike, seven times in one round
	self.m_StuckTimes = {} -- ... and how often
	self.m_ArmourMesh, self.m_ArmourDanger = nil, nil
	self.m_TankMesh, self.m_TankRoads = nil, nil
end

local function _Flat(p_A, p_B)
	return math.sqrt((p_A.x - p_B.x) ^ 2 + (p_A.z - p_B.z) ^ 2)
end

---The vehicle a bot sits in and its seat, or nil.
local function _Seat(p_Bot)
	local s_Player = p_Bot.m_Player
	if s_Player == nil or s_Player.soldier == nil then return nil end
	local s_Vehicle = s_Player.controlledControllable
	if s_Vehicle == nil or s_Vehicle == s_Player.soldier then return nil end
	return s_Vehicle, s_Player.controlledEntryId
end

local function _VehicleById(p_InstanceId)
	local s_Iterator = EntityManager:GetIterator('ServerVehicleEntity')
	local s_Entity = s_Iterator:Next()
	while s_Entity ~= nil do
		if s_Entity.instanceId == p_InstanceId then return ControllableEntity(s_Entity) end
		s_Entity = s_Iterator:Next()
	end
	return nil
end

---A mod's own land vehicle is not in the vehicle table, so no bot could enter or drive it: it gets a generic
---transport entry (the Humvee's figures) the first time a bot is sent into it.
local function _Known(p_Vehicle)
	local s_Name = m_Vehicles:GetVehicleNameOfEntity(p_Vehicle)
	if s_Name == nil or s_Name == '' then return false end
	if VehicleData[s_Name] ~= nil then return true end
	local s_Lower = s_Name:lower()
	for _, l_Part in ipairs(NO_TRANSPORT) do
		if s_Lower:find(l_Part, 1, true) then return false end
	end
	VehicleData[s_Name] = {
		Name = '[' .. s_Name .. ']',
		Type = VehicleTypes.LightVehicle,
		Terrain = VehicleTerrains.Land,
		Parts = { -1, 19, -1, -1 },
		Speed = { 300, 610, 300, 300 },
		Drop = { 0.0, 9.81, 0.0, 0.0 },
		FirstPassengerSeat = 3,
		Offset = { Vec3(0, 0, 0), Vec3(0.252, -0.098, 0.450), Vec3(0, 0, 0), Vec3(0, 0, 0) },
	}
	m_Logger:Write('vehicle ' .. s_Name .. ' is not in the vehicle table: registered as a generic land transport')
	return true
end

---The places of the vehicles that stand, without p_Own. A weapon on a tripod or a beacon is a vehicle entity with one seat.
---@return Vec3[]
function VehicleCommands:Standing(p_Own)
	local s_List = {}
	local s_Iterator = EntityManager:GetIterator('ServerVehicleEntity')
	local s_Entity = s_Iterator:Next()
	while s_Entity ~= nil do
		pcall(function() -- an entity on its way out has no transform any more
			local s_Vehicle = ControllableEntity(s_Entity)
			if (p_Own ~= nil and s_Vehicle.instanceId == p_Own.instanceId) or s_Vehicle.entryCount < 2 then return end
			local s_Velocity = PhysicsEntity(s_Entity).velocity
			if s_Velocity.x ^ 2 + s_Velocity.z ^ 2 < PARKED_SPEED ^ 2 then s_List[#s_List + 1] = s_Vehicle.transform.trans:Clone() end
		end)
		s_Entity = s_Iterator:Next()
	end
	return s_List
end

---The tight and the steep points of the mesh cost armour a detour: a tank stood ten minutes on a rubble slope that a jeep
---climbs, and the way round is 3 % longer. Worked out once per mesh.
---@param p_Own? ControllableEntity
---@return table<integer, number>|nil
function VehicleCommands:_ArmourDanger(p_Mesh, p_Own)
	local s_Data = p_Own ~= nil and p_Mesh.Points ~= nil and m_Vehicles:GetVehicleByEntity(p_Own) or nil
	if s_Data == nil or not (m_Vehicles:IsVehicleType(s_Data, VehicleTypes.Tank) or m_Vehicles:IsVehicleType(s_Data, VehicleTypes.IFV)) then return nil end
	if self.m_ArmourMesh ~= p_Mesh then
		self.m_ArmourMesh, self.m_ArmourDanger = p_Mesh, {}
		for l_Index, l_Point in pairs(p_Mesh.Points) do
			local s_Bad = (l_Point.Clearance or 99.0) < ARMOUR_ROOM
			for _, l_Edge in ipairs(p_Mesh.Neighbours ~= nil and p_Mesh.Neighbours[l_Index] or {}) do
				local s_Other = p_Mesh.Points[l_Edge.To]
				local s_Flat = math.sqrt((s_Other.X - l_Point.X) ^ 2 + (s_Other.Z - l_Point.Z) ^ 2)
				s_Bad = s_Bad or math.abs(s_Other.Y - l_Point.Y) > ARMOUR_SLOPE * s_Flat
			end
			if s_Bad then self.m_ArmourDanger[l_Index] = ARMOUR_COST end
		end
	end
	local s_Copy = {}
	for l_Index, l_Cost in pairs(self.m_ArmourDanger) do s_Copy[l_Index] = l_Cost end
	return s_Copy
end

---Roads a tank is too wide for cost it a detour. The bake plans for transports: on XP1_001 four Abrams in five slid off a
---ledge with 1.6 m beside the line, into a pit it took minutes to leave, where every LAV got through.
---@param p_Own? ControllableEntity
---@return table<integer, table<integer, number>>|nil metres added per direction of a road (NavZones:Route)
function VehicleCommands:TankRoads(p_Mesh, p_Own)
	local s_Data = p_Own ~= nil and p_Mesh.Neighbours ~= nil and m_Vehicles:GetVehicleByEntity(p_Own) or nil
	if s_Data == nil or not m_Vehicles:IsVehicleType(s_Data, VehicleTypes.Tank) then return nil end
	if self.m_TankMesh ~= p_Mesh then
		self.m_TankMesh, self.m_TankRoads = p_Mesh, {}
		for l_From, l_Edges in pairs(p_Mesh.Neighbours) do
			local s_Costs, s_Seen = {}, {}
			for _, l_Edge in ipairs(l_Edges) do
				-- of two roads between the same points the first is the one driven (NavZones:Positions)
				if not s_Seen[l_Edge.To] and (l_Edge.Clearance or 99.0) < TANK_ROOM then s_Costs[l_Edge.To] = TANK_COST end
				s_Seen[l_Edge.To] = true
			end
			self.m_TankRoads[l_From] = next(s_Costs) ~= nil and s_Costs or nil
		end
	end
	return self.m_TankRoads
end

---Extra route costs around vehicles left stuck, for armour on tight and steep ground, and around vehicles that stand where there is no room to pass them (two
---transports left at the end of their rides closed a chicane, and a tank pushed against them for the rest of a round);
---nil for none (BotCommands:RouteVehicle).
---@param p_Own? ControllableEntity the vehicle that gets the route
---@return table<integer, number>|nil
function VehicleCommands:WreckDanger(p_Mesh, p_Own)
	local s_Danger = self:_ArmourDanger(p_Mesh, p_Own)
	local s_Armour, s_Closed = s_Danger ~= nil, {}
	for _, l_Pos in ipairs(self:Standing(p_Own)) do
		for _, l_Index in ipairs(m_NavZones:PointsAround(p_Mesh, l_Pos, PARKED_RADIUS) or {}) do
			local s_Point = p_Mesh.Points ~= nil and p_Mesh.Points[l_Index] or nil
			if s_Point ~= nil and (s_Point.Clearance or 0.0) < PARKED_ROOM and math.abs(s_Point.Y - l_Pos.y) < 4.0 then
				s_Danger = s_Danger or {}
				s_Danger[l_Index] = (s_Danger[l_Index] or 0) + PARKED_COST
			end
		end
	end
	for l_Place, l_Pos in ipairs(self.m_StuckAt) do
		for _, l_Index in ipairs(m_NavZones:PointsAround(p_Mesh, l_Pos, STUCK_RADIUS) or {}) do
			s_Danger = s_Danger or {}
			s_Danger[l_Index] = (s_Danger[l_Index] or 0) + STUCK_COST
			for _, l_Edge in ipairs(p_Mesh.Neighbours ~= nil and p_Mesh.Neighbours[l_Index] or {}) do
				if l_Edge.Unsure and (s_Armour or l_Edge.Mask == nil) and (self.m_StuckTimes[l_Place] or 1) >= l_Edge.Unsure then s_Closed[l_Index], s_Closed[l_Edge.To] = true, true end
			end
		end
	end
	for l_Index in pairs(s_Closed) do s_Danger[l_Index] = (s_Danger[l_Index] or 0) + CLOSED_COST end
	for l_Id, l_Wreck in pairs(self.m_Wrecks) do
		local s_Ok, s_Pos = pcall(function() return l_Wreck.Entity.transform.trans end)
		if not s_Ok or s_Pos == nil or s_Pos:Distance(l_Wreck.Pos) > WRECK_MOVED then
			self.m_Wrecks[l_Id] = nil
		else
			s_Danger = s_Danger or {}
			for _, l_Index in ipairs(m_NavZones:PointsAround(p_Mesh, l_Wreck.Pos, WRECK_RADIUS) or {}) do
				s_Danger[l_Index] = (s_Danger[l_Index] or 0) + WRECK_COST
			end
		end
	end
	return s_Danger
end

function VehicleCommands:_Enter(p_Command, p_Id, p_Bot)
	local s_Vehicle = _VehicleById(math.tointeger(tonumber(p_Command.vehicle) or -1))
	if s_Vehicle == nil then return self.m_Do.Status(p_Id, 'failed', 'no such vehicle') end
	if not _Known(s_Vehicle) then return self.m_Do.Status(p_Id, 'failed', 'not a vehicle a bot drives') end
	if _Seat(p_Bot) == nil then
		local s_Distance = p_Bot.m_Player.soldier.worldTransform.trans:Distance(s_Vehicle.transform.trans)
		if s_Distance > ENTER_RANGE then return self.m_Do.Status(p_Id, 'failed', string.format('%.0f m from the vehicle', s_Distance)) end
		-- the driver flag for everybody: without it fun-bots wants one of its own vehicle paths nearby
		local s_Code = p_Bot:_EnterVehicleEntity(s_Vehicle, true)
		if s_Code ~= 0 then return self.m_Do.Status(p_Id, 'failed', 'cannot get in (' .. tostring(s_Code) .. ')') end
	end
	self.m_Do.Command(p_Bot, p_Id, {}) -- sits still until told to drive
	local _, s_Seat = _Seat(p_Bot)
	return self.m_Do.Status(p_Id, 'done', 'seat ' .. tostring(s_Seat))
end

---A route from where the vehicle stands, given to the driver. nil + reason without one.
function VehicleCommands:_Route(p_Drive, p_Now)
	local s_Points, s_Reach, s_Note = self.m_Do.Route(p_Drive.Bot, p_Drive.Target, p_Drive.Near == nil)
	if s_Points == nil then return nil, s_Reach end
	self.m_Do.Command(p_Drive.Bot, p_Drive.Id, s_Points)
	-- the mod already waited for its passengers
	p_Drive.Bot._VehicleWaitTimer = 0.0
	p_Drive.Bot._VehicleWaited = 0.0
	p_Drive.Reach, p_Drive.Start = s_Reach, p_Drive.Vehicle.transform.trans:Clone()
	p_Drive.Since, p_Drive.ProgressAt = p_Now, p_Now
	p_Drive.Moved, p_Drive.Left, p_Drive.ToNext, p_Drive.Held = false, nil, nil, nil
	return s_Points, s_Note
end

---@return boolean false: not a vehicle kind
function VehicleCommands:Start(p_Command, p_Id, p_Bot, p_Now)
	if p_Command.kind == 'enter' then
		self:_Enter(p_Command, p_Id, p_Bot)
	elseif p_Command.kind == 'exit' then
		if _Seat(p_Bot) ~= nil then p_Bot:ExitVehicle() end
		self.m_Do.Command(p_Bot, p_Id, {})
		self.m_Do.Status(p_Id, 'done', 'getting out')
	elseif p_Command.kind == 'drive' then
		local s_Vehicle, s_Seat = _Seat(p_Bot)
		if s_Vehicle == nil or s_Seat ~= 0 then
			self.m_Do.Status(p_Id, 'failed', 'not a driver')
			return true
		end
		local s_Drive = { Id = p_Id, Bot = p_Bot, Vehicle = s_Vehicle, Target = Vec3(p_Command.x, p_Command.y or 0, p_Command.z), Reroutes = 0,
			Near = tonumber(p_Command.near) }
		local s_Points, s_Note = self:_Route(s_Drive, p_Now)
		if s_Points == nil then
			self.m_Do.Status(p_Id, 'failed', s_Note)
			return true
		end
		self.m_Drives[p_Id] = s_Drive
		m_Logger:Write(string.format('drive %s: %s, %d way-points, %s', tostring(p_Id), tostring(p_Bot.m_Player.name), #s_Points, tostring(s_Note)))
		self.m_Do.Status(p_Id, 'executing', s_Note)
	else
		return false
	end
	return true
end

---Claims the narrow edge ahead, or parks the route while another vehicle holds it. true: waiting.
function VehicleCommands:_Narrow(p_Drive, p_Here, p_Now)
	local s_Me = p_Drive.Vehicle.instanceId
	local s_Points = p_Drive.Held or p_Drive.Bot._FollowWayPoints
	local s_Ahead, s_Want = {}, nil
	for l_Index = 1, math.min(#s_Points, 16) do
		local s_Edge = s_Points[l_Index].Narrow
		if s_Edge ~= nil then
			s_Ahead[s_Edge] = true
			if s_Want == nil and _Flat(p_Here, s_Points[l_Index].Position) < NARROW_CLAIM then s_Want = s_Edge end
		end
	end
	for l_Edge, l_Claim in pairs(self.m_Claims) do
		if l_Claim.Vehicle == s_Me and not s_Ahead[l_Edge] then self.m_Claims[l_Edge] = nil end
	end
	if s_Want == nil then return false end
	local s_Claim = self.m_Claims[s_Want]
	if s_Claim == nil or s_Claim.Vehicle == s_Me or p_Now - s_Claim.At > NARROW_STALE then
		self.m_Claims[s_Want] = { Vehicle = s_Me, At = p_Now }
		if p_Drive.Held ~= nil then
			self.m_Do.Command(p_Drive.Bot, p_Drive.Id, p_Drive.Held)
			p_Drive.Held, p_Drive.ProgressAt = nil, p_Now
		end
		return false
	end
	if p_Drive.Held == nil then
		p_Drive.Held, p_Drive.HeldAt = s_Points, p_Now
		self.m_Do.Command(p_Drive.Bot, p_Drive.Id, {})
	end
	p_Drive.ProgressAt = p_Now
	if p_Now - p_Drive.HeldAt > NARROW_WAIT then
		p_Drive.HeldAt = p_Now
		if self:_Route(p_Drive, p_Now) ~= nil then return false end
	end
	return true
end

---@return string|nil status, string|nil note, boolean|nil wreck nil: still driving
function VehicleCommands:_Progress(p_Drive, p_Now)
	local s_Bot = p_Drive.Bot
	if not self.m_Do.Carries(s_Bot, p_Drive.Id) then return 'failed', 'given another order or died' end
	local s_Vehicle, s_Seat = _Seat(s_Bot)
	if s_Vehicle ~= p_Drive.Vehicle or s_Seat ~= 0 then return 'failed', 'no longer the driver' end
	local s_Here = s_Vehicle.transform.trans
	if (s_Bot._RemoteYieldBlocked or s_Bot._RemoteBehind == 'mate' and p_Now - (s_Bot._RemoteBehindAt or -10.0) < 1.0) and p_Now - (p_Drive.AsideAt or -10.0) > ASIDE_EVERY then
		p_Drive.AsideAt = p_Now
		if self.m_Do.StepAside ~= nil then self.m_Do.StepAside(s_Bot, s_Vehicle) end
	end
	if self:_Narrow(p_Drive, s_Here, p_Now) then return nil end
	local s_Points = s_Bot._FollowWayPoints
	if _Flat(s_Here, p_Drive.Reach) <= ARRIVED or (p_Drive.Near ~= nil and _Flat(s_Here, p_Drive.Target) <= p_Drive.Near) then
		return 'done', string.format('%.0f m from the point', _Flat(s_Here, p_Drive.Target))
	end
	-- Progress is along the route (a point passed, or 3 m nearer to the next than ever), not displacement: a vehicle
	-- backing up and trying again moves to and fro for minutes.
	local s_ToNext = s_Points[1] and _Flat(s_Here, s_Points[1].Position) or 0.0
	if p_Drive.Left == nil or #s_Points < p_Drive.Left or s_ToNext < p_Drive.ToNext - 3.0 then
		p_Drive.Left, p_Drive.ToNext, p_Drive.ProgressAt = #s_Points, s_ToNext, p_Now
	end
	p_Drive.Moved = p_Drive.Moved or s_Here:Distance(p_Drive.Start) >= DRIVE_MOVED
	if #s_Points > 0 and p_Now - p_Drive.ProgressAt <= ((p_Drive.Moved or p_Drive.Reroutes > 0) and DRIVE_STUCK or DRIVE_START) then return nil end
	local s_Where = string.format('at (%.0f, %.0f, %.0f), %.0f m from the point', s_Here.x, s_Here.y, s_Here.z, _Flat(s_Here, p_Drive.Target))
	local s_New = true
	for l_Place, l_Pos in ipairs(self.m_StuckAt) do
		if _Flat(l_Pos, s_Here) <= STUCK_RADIUS then
			s_New, self.m_StuckTimes[l_Place] = false, (self.m_StuckTimes[l_Place] or 1) + 1
		end
	end
	if s_New then self.m_StuckAt[#self.m_StuckAt + 1] = s_Here:Clone() end
	if p_Drive.Reroutes < DRIVE_REROUTES then
		p_Drive.Reroutes = p_Drive.Reroutes + 1
		if self:_Route(p_Drive, p_Now) ~= nil then
			m_Logger:Write(string.format('drive %s: stuck %s, routed again (%d)', tostring(p_Drive.Id), s_Where, p_Drive.Reroutes))
			return nil
		end
	end
	return 'failed', 'stuck ' .. s_Where, true
end

function VehicleCommands:Update(p_Now)
	for l_Id, l_Drive in pairs(self.m_Drives) do
		local s_Ok, s_Status, s_Note, s_Wreck = pcall(self._Progress, self, l_Drive, p_Now)
		if not s_Ok then s_Status, s_Note = 'failed', 'fun-bots error: ' .. tostring(s_Status) end -- the vehicle is gone
		if s_Status ~= nil then
			self.m_Drives[l_Id] = nil
			pcall(function()
				for l_Edge, l_Claim in pairs(self.m_Claims) do
					if l_Claim.Vehicle == l_Drive.Vehicle.instanceId then self.m_Claims[l_Edge] = nil end
				end
				if s_Wreck then self.m_Wrecks[l_Drive.Vehicle.instanceId] = { Pos = l_Drive.Vehicle.transform.trans:Clone(), Entity = l_Drive.Vehicle } end
				if self.m_Do.Carries(l_Drive.Bot, l_Id) then self.m_Do.Command(l_Drive.Bot, l_Id, {}) end -- halts there
			end)
			m_Logger:Write(string.format('drive %s: %s, %s', tostring(l_Id), s_Status, tostring(s_Note)))
			self.m_Do.Status(l_Id, s_Status, s_Note)
		end
	end
end

if g_VehicleCommands == nil then
	---@type VehicleCommands
	g_VehicleCommands = VehicleCommands()
end

return g_VehicleCommands
