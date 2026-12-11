---@class VehicleMovement
---@overload fun():VehicleMovement
VehicleMovement = class('VehicleMovement')

---@type Logger
local m_Logger = Logger('Bot', Debug.Server.BOT)
---@type Utilities
local m_Utilities = require('__shared/Utilities')
---@type Vehicles
local m_Vehicles = require('Vehicles')
---@type PathSwitcher
local m_PathSwitcher = require('PathSwitcher')
---@type NodeCollection
local m_NodeCollection = require('NodeCollection')

-- Obstacle detection of ground vehicles.
local VEHICLE_OBSTACLE_STANDSTILL_SPEED = 0.8     -- Horizontal m/s below which the vehicle counts as standing.
local VEHICLE_OBSTACLE_STANDSTILL_TIME = 1.5      -- Seconds of standstill before the obstacle-sequence starts.
local VEHICLE_OBSTACLE_RESOLVED_PROGRESS = 3.0    -- Meters closer to the target than at the start of the sequence.

-- Driving the vehicle-network of a zone (NavZones, BotZoneMovement).
local VEHICLE_ZONE_REACH = 4.0         -- Horizontal metres to a position that count as reached.
local VEHICLE_ZONE_REACH_HEIGHT = 3.0
local VEHICLE_ZONE_MIN_PROGRESS = 0.5  -- Metres closer to the target that count as progress.
local VEHICLE_ZONE_STUCK_TIME = 3.0    -- Seconds without progress before the vehicle reverses.
local VEHICLE_ZONE_REVERSE_TIME = 2.0
local VEHICLE_ZONE_REVERSES = 3        -- Reverses before the connection is given up.

function VehicleMovement:__init()
	-- Nothing to do.
end

---Detects a standing ground vehicle. A short standstill (starting, turning on the spot) is no obstacle.
---@param p_Bot Bot
---@param p_Vehicle ControllableEntity
---@param p_Distance number distance to the target point
---@param p_DeltaTime number
---@return boolean true if the obstacle-sequence has to start
function VehicleMovement:_DetectObstacle(p_Bot, p_Vehicle, p_Distance, p_DeltaTime)
	local s_Velocity = PhysicsEntity(p_Vehicle).velocity
	local s_Speed = math.sqrt(s_Velocity.x * s_Velocity.x + s_Velocity.z * s_Velocity.z)

	if s_Speed < VEHICLE_OBSTACLE_STANDSTILL_SPEED then
		p_Bot._LowSpeedTimer = p_Bot._LowSpeedTimer + p_DeltaTime
	else
		p_Bot._LowSpeedTimer = 0.0
	end

	if p_Bot._LowSpeedTimer >= VEHICLE_OBSTACLE_STANDSTILL_TIME then
		p_Bot._LowSpeedTimer = 0.0
		p_Bot._ObstacleStartDistance = p_Distance
		return true
	end

	return false
end

-- Metres a vehicle has to be driven before an "exit" on its path counts.
local VEHICLE_EXIT_MIN_DRIVE = 50.0

-- A target point closer than this (horizontally) gives no direction to steer to.
local VEHICLE_STEER_MIN_DISTANCE = 1.5

-- The driver waits for passengers on their way to the vehicle (GameDirector:PassengersComing) at most this many seconds
-- in all, checking again every VEHICLE_WAIT_STEP.
local VEHICLE_WAIT_MAX = 25.0
local VEHICLE_WAIT_STEP = 1.0

---@param p_DeltaTime number
---@param p_Bot Bot
function VehicleMovement:UpdateNormalMovementVehicle(p_DeltaTime, p_Bot)
	if p_Bot._VehicleWaitTimer > 0.0 then
		p_Bot._VehicleWaitTimer = p_Bot._VehicleWaitTimer - p_DeltaTime
		p_Bot._VehicleWaited = p_Bot._VehicleWaited + p_DeltaTime
		-- Teammates on their way to get in (passengers sent to the vehicle): a while longer.
		if p_Bot._VehicleWaitTimer <= 0.0 and p_Bot._VehicleWaited < VEHICLE_WAIT_MAX
			and g_GameDirector:PassengersComing(p_Bot.m_Player.controlledControllable, p_Bot.m_Player.teamId) then
			p_Bot._VehicleWaitTimer = VEHICLE_WAIT_STEP
		end
		if p_Bot._VehicleWaitTimer <= 0.0 then
			p_Bot._VehicleWaited = 0.0
			g_GameDirector:_SetVehicleObjectiveState(p_Bot.m_Player.controlledControllable.transform.trans:Clone(), false)
		else
			return
		end
	end

	if p_Bot._VehicleTakeoffTimer > 0.0 then
		p_Bot._VehicleTakeoffTimer = p_Bot._VehicleTakeoffTimer - p_DeltaTime
	end

	if p_Bot._RemoteWalk ~= nil then
		self:_UpdateRemoteDrive(p_Bot)
		return
	end

	-- In the zone of the objective the vehicle drives the vehicle-network of the zone.
	if p_Bot.m_Zone ~= nil and p_Bot.m_Zone.Vehicle and self:_UpdateZoneMovementVehicle(p_DeltaTime, p_Bot) then
		return
	end


	-- Move along points.
	if m_NodeCollection:Get(1, p_Bot._PathIndex) ~= nil then -- Check for valid point.
		-- Get next point.
		-- Apply the turnaround at the end of reversing paths, otherwise the vehicle circles around the last node.
		local s_ActivePointIndex, s_InvertPathDirection = p_Bot:_GetWayIndex(0)
		p_Bot._CurrentWayPoint = s_ActivePointIndex
		p_Bot._InvertPathDirection = s_InvertPathDirection

		local s_Point = nil
		local s_NextPoint = nil
		local s_PointIncrement = 1

		s_Point = m_NodeCollection:Get(s_ActivePointIndex, p_Bot._PathIndex)

		if not p_Bot._InvertPathDirection then
			s_NextPoint = m_NodeCollection:Get(p_Bot:_GetWayIndex(1), p_Bot._PathIndex)
		else
			s_NextPoint = m_NodeCollection:Get(p_Bot:_GetWayIndex(-1), p_Bot._PathIndex)
		end

		if s_Point == nil then
			return
		end

		-- Where the bot started driving: a vehicle that spawns at the end of a path with an "exit" there (XP5_003: dirt
		-- bikes at A) is left at once, by one bot after the other.
		local s_VehicleEntity = p_Bot.m_Player.controlledControllable
		local s_Here = s_VehicleEntity ~= nil and s_VehicleEntity.transform.trans or nil
		if p_Bot._VehicleStart == nil and s_Here ~= nil then
			p_Bot._VehicleStart = s_Here:Clone()
		end
		local s_Driven = s_Here ~= nil and p_Bot._VehicleStart ~= nil and s_Here:Distance(p_Bot._VehicleStart) >= VEHICLE_EXIT_MIN_DRIVE

		-- Execute Action if needed.
		if p_Bot._ActiveAction == BotActionFlags.OtherActionActive then
			if s_Point.Data ~= nil and s_Point.Data.Action ~= nil then
				if s_Point.Data.Action.type == 'exit' and not s_Driven then
					-- Not driven anywhere yet: drive on, past the point (at the end of the path it turns round). Else the next
					-- point at the end of a path was this one again, the action came again and again: XP5_003, dirt bikes
					-- taken at A circled the end of their path there until they counted as stuck.
					p_Bot:_ResetActionFlag(BotActionFlags.OtherActionActive)
					p_Bot._CurrentWayPoint = s_ActivePointIndex + (p_Bot._InvertPathDirection and -1 or 1)
					p_Bot._LastWayDistance = 1000.0
					return
				elseif s_Point.Data.Action.type == 'exit' then
					p_Bot:_ResetActionFlag(BotActionFlags.OtherActionActive)
					local s_OnlyPassengers = false
					if s_Point.Data.Action.onlyPassengers ~= nil and s_Point.Data.Action.onlyPassengers == true then
						s_OnlyPassengers = true
					end

					-- Let all other bots exit the vehicle.
					if s_VehicleEntity ~= nil then
						for i = 1, (s_VehicleEntity.entryCount - 1) do
							local s_Player = s_VehicleEntity:GetPlayerInEntry(i)
							local s_IsPassenger = m_Vehicles:IsPassengerSeat(p_Bot.m_ActiveVehicle, i)
							local s_ShouldExit = not s_OnlyPassengers or s_IsPassenger

							if s_ShouldExit and s_Player ~= nil then
								Events:Dispatch('Bot:ExitVehicle', s_Player.id)
							end
						end
					end
					-- Exit Vehicle.
					if not s_OnlyPassengers then
						p_Bot:ExitVehicle()
					end
				elseif p_Bot._ActionTimer <= s_Point.Data.Action.time then
					for l_Index = 1, #s_Point.Data.Action.inputs do
						local l_Input = s_Point.Data.Action.inputs[l_Index]
						p_Bot:_SetInput(l_Input, 1)
					end
				end
			else
				p_Bot:_ResetActionFlag(BotActionFlags.OtherActionActive)
			end

			p_Bot._ActionTimer = p_Bot._ActionTimer - p_DeltaTime

			if p_Bot._ActionTimer <= 0.0 then
				p_Bot:_ResetActionFlag(BotActionFlags.OtherActionActive)
			end

			if p_Bot._ActiveAction == BotActionFlags.OtherActionActive then
				return -- DON'T EXECUTE ANYTHING ELSE.
			else
				if s_NextPoint then
					s_Point = s_NextPoint
				end
			end
		end

		if s_Point.SpeedMode ~= BotMoveSpeeds.NoMovement then -- Movement.
			p_Bot._WayWaitTimer = 0.0
			p_Bot.m_ActiveSpeedValue = s_Point.SpeedMode -- Speed.

			-- To-do: use vehicle transform also for trace?
			local s_Vehicle = p_Bot.m_Player.controlledControllable
			local s_VehiclePos = s_Vehicle.transform.trans
			local s_DifferenceY = s_Point.Position.z - s_VehiclePos.z
			local s_DifferenceX = s_Point.Position.x - s_VehiclePos.x
			local s_DistanceFromTarget = math.sqrt(s_DifferenceX ^ 2 + s_DifferenceY ^ 2)
			local s_HeightDistance = math.abs(s_Point.Position.y - s_VehiclePos.y)
			local s_StuckSkip = false

			-- Detect obstacle and move over or around.
			local s_CurrentWayPointDistance = s_VehiclePos:Distance(s_Point.Position)

			if s_CurrentWayPointDistance > p_Bot._LastWayDistance + 0.02 and p_Bot._ObstacleSequenceTimer == 0 then
				-- Skip one point.
				s_DistanceFromTarget = 0
				s_HeightDistance = 0
			end

			p_Bot._TargetPoint = s_Point
			p_Bot._NextTargetPoint = s_NextPoint

			if m_Vehicles:IsAirVehicle(p_Bot.m_ActiveVehicle) then
				if math.abs(s_CurrentWayPointDistance - p_Bot._LastWayDistance) < 0.02 or p_Bot._ObstacleSequenceTimer ~= 0 then
					p_Bot._ObstacleRetryCounter = 0
					p_Bot._ObstacleSequenceTimer = 0
					s_DistanceFromTarget = 0
					s_HeightDistance = 0

					s_PointIncrement = 1
				end
			elseif p_Bot._ObstacleSequenceTimer ~= 0 or self:_DetectObstacle(p_Bot, s_Vehicle, s_CurrentWayPointDistance, p_DeltaTime) then
				if p_Bot._ObstacleRetryCounter % 2 == 0 and
					s_CurrentWayPointDistance < p_Bot._ObstacleStartDistance - VEHICLE_OBSTACLE_RESOLVED_PROGRESS then
					-- Got along again (checked while driving forward, reversing increases the distance).
					-- The retry-counter is kept, so a vehicle that gets stuck at the same spot again still escalates.
					p_Bot._ObstacleSequenceTimer = 0
					p_Bot._LowSpeedTimer = 0.0
				else
					-- Try to get around obstacle.
					if p_Bot._ObstacleRetryCounter % 2 == 0 then
						if p_Bot._ObstacleSequenceTimer < 4.0 then
							p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.Sprint -- Full throttle.
						end
					else
						if p_Bot._ObstacleSequenceTimer < 2.0 then
							p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.Backwards
						end
					end

					if (p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.Backwards and p_Bot._ObstacleSequenceTimer > 3.0) or
						(p_Bot.m_ActiveSpeedValue ~= BotMoveSpeeds.Backwards and p_Bot._ObstacleSequenceTimer > 5.0) then
						p_Bot._ObstacleSequenceTimer = 0
						p_Bot._ObstacleRetryCounter = p_Bot._ObstacleRetryCounter + 1
					end

					p_Bot._ObstacleSequenceTimer = p_Bot._ObstacleSequenceTimer + p_DeltaTime
					p_Bot._StuckTimer = p_Bot._StuckTimer + p_DeltaTime

					if p_Bot._StuckTimer > Registry.BOT.VEHICLE_STUCK_EXIT_TIME then
						-- Nothing helped (flipped, stuck in terrain, ...): everybody continues on foot, and the vehicle is
						-- left alone for a while (else the next bot got in at once).
						m_Logger:Write(p_Bot.m_Player.name .. ' got stuck in vehicle. Exit')
						g_GameDirector:VehicleStuck(p_Bot, 'obstacle')
						return
					end

					if p_Bot._ObstacleRetryCounter >= 4 then -- Try next waypoint.
						p_Bot._ObstacleRetryCounter = 0
						s_StuckSkip = true

						s_DistanceFromTarget = 0
						s_HeightDistance = 0

						-- Teleport if stuck.
						if Config.TeleportIfStuck and
							m_Utilities:CheckProbability(Registry.BOT.PROBABILITY_TELEPORT_IF_STUCK_IN_VEHICLE) then
							local s_Transform = s_Vehicle.transform:Clone()
							s_Transform.trans = p_Bot._TargetPoint.Position
							if p_Bot._NextTargetPoint then
								s_Transform:LookAtTransform(p_Bot._TargetPoint.Position, p_Bot._NextTargetPoint.Position)
							end
							s_Vehicle.transform = s_Transform
							m_Logger:Write('teleported in vehicle of ' .. p_Bot.m_Player.name)
						else
							if MathUtils:GetRandomInt(1, 2) == 1 then
								s_PointIncrement = 1
							else
								s_PointIncrement = -1
							end
						end
					end
				end
			end

			p_Bot._LastWayDistance = s_CurrentWayPointDistance

			local s_TargetDistanceSpeed = Registry.BOT.TARGET_DISTANCE_WAYPOINT * 5

			if m_Vehicles:IsAirVehicle(p_Bot.m_ActiveVehicle) then
				s_TargetDistanceSpeed = Registry.BOT.TARGET_DISTANCE_WAYPOINT_AIR
			end

			if p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.Sprint then
				s_TargetDistanceSpeed = s_TargetDistanceSpeed * 6
			elseif p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.SlowCrouch then
				s_TargetDistanceSpeed = s_TargetDistanceSpeed * 4
			elseif p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.VerySlowProne then
				s_TargetDistanceSpeed = s_TargetDistanceSpeed * 3
			end

			-- Check for reached target.
			if s_DistanceFromTarget <= s_TargetDistanceSpeed and s_HeightDistance <= Registry.BOT.TARGET_HEIGHT_DISTANCE_WAYPOINT then
				-- CHECK FOR ACTION.
				if s_Point.Data.Action ~= nil then
					local s_Action = s_Point.Data.Action

					if g_GameDirector:CheckForExecution(s_Point, p_Bot.m_Player.teamId, true) then
						p_Bot._ActiveAction = BotActionFlags.OtherActionActive

						if s_Action.time ~= nil then
							p_Bot._ActionTimer = s_Action.time
						else
							p_Bot._ActionTimer = 0.0
						end

						if s_Action.yaw ~= nil then
							p_Bot._TargetYaw = s_Action.yaw
						end

						if s_Action.pitch ~= nil then
							p_Bot._TargetPitch = s_Action.pitch
						end

						return -- DON'T DO ANYTHING ELSE ANY MORE.
					end
				end

				-- A junction of the vehicle-network of the zone of the objective: drive it from now on.
				if p_Bot:_CheckForVehicleZoneEntry(s_Point) then
					p_Bot._CurrentWayPoint = s_Point.PointIndex
					return
				end

				-- CHECK FOR PATH-SWITCHES.
				---@type Waypoint|nil
				local s_NewWaypoint = nil
				local s_SwitchPath = false
				s_SwitchPath, s_NewWaypoint = m_PathSwitcher:GetNewPath(p_Bot, p_Bot.m_Id, s_Point, p_Bot._Objective, true,
					p_Bot.m_Player.teamId, p_Bot.m_ActiveVehicle)

				if p_Bot.m_Player.soldier == nil then
					return
				end

				if s_SwitchPath == true and not p_Bot._OnSwitch and s_NewWaypoint then
					if p_Bot._Objective ~= '' then
						-- 'Best' direction for objective on switch.
						local s_Direction = m_NodeCollection:ObjectiveDirection(s_NewWaypoint, p_Bot._Objective, true)
						if s_Direction then
							p_Bot._InvertPathDirection = (s_Direction == 'Previous')
						end
					else
						-- Random path direction on switch.
						p_Bot._InvertPathDirection = MathUtils:GetRandomInt(1, 2) == 1
					end

					p_Bot._PathIndex = s_NewWaypoint.PathIndex
					p_Bot._CurrentWayPoint = s_NewWaypoint.PointIndex
					p_Bot._OnSwitch = true
				else
					p_Bot._OnSwitch = false

					if p_Bot._InvertPathDirection then
						p_Bot._CurrentWayPoint = s_ActivePointIndex - s_PointIncrement
					else
						p_Bot._CurrentWayPoint = s_ActivePointIndex + s_PointIncrement
					end
				end

				if not s_StuckSkip then
					p_Bot._StuckTimer = 0.0
					p_Bot._ObstacleRetryCounter = 0
				end
				p_Bot._ObstacleSequenceTimer = 0
				p_Bot._LowSpeedTimer = 0.0
				p_Bot._LastWayDistance = 1000.0
			end
		else -- Wait mode.
			p_Bot._WayWaitTimer = p_Bot._WayWaitTimer + p_DeltaTime
			p_Bot._LowSpeedTimer = 0.0

			self:UpdateVehicleLookAround(p_Bot, p_DeltaTime)

			if p_Bot._WayWaitTimer > s_Point.OptValue then
				p_Bot._WayWaitTimer = 0.0

				if p_Bot._InvertPathDirection then
					p_Bot._CurrentWayPoint = s_ActivePointIndex - 1
				else
					p_Bot._CurrentWayPoint = s_ActivePointIndex + 1
				end
			end
		end
	end
end

-- A point of a remote drive closer than this (horizontally) is reached.
local REMOTE_DRIVE_REACHED = 4.0
local REMOTE_DRIVE_MAX_SPEED = 14.0   -- m/s top speed of a remote drive (downhill runs reached 20 into the canal)
local REMOTE_DRIVE_NARROW_SPEED = 6.0 -- m/s on a narrow edge
local REMOTE_DRIVE_YIELD_AHEAD = 8.0  -- metres: a teammate on foot this far ahead...
local REMOTE_DRIVE_YIELD_SIDE = 2.5   -- ...and this near the vehicle's line makes it brake
local REMOTE_DRIVE_YIELD_CLOSE = 4.0  -- metres: a teammate this close ahead holds the vehicle, no creeping
local REMOTE_DRIVE_YIELD_WAIT = 5.0   -- seconds braked for a teammate before creeping on
local REMOTE_DRIVE_CREEP = 2.0        -- m/s past a teammate who does not move
local REMOTE_DRIVE_TRAFFIC_AHEAD = 15.0 -- metres: a moving vehicle this far ahead...
local REMOTE_DRIVE_TRAFFIC_SIDE = 3.0   -- ...and this near our line is traffic
local REMOTE_DRIVE_FOLLOW_GAP = 7.0     -- metres: closer behind a vehicle than this, stop
local REMOTE_DRIVE_PASS_SPEED = 4.0     -- m/s past oncoming or crossing traffic
local REMOTE_DRIVE_DECEL = 4.0       -- m/s^2 assumed braking, for when to start braking before a corner
local REMOTE_DRIVE_REACHED_NARROW = 1.5 -- on a narrow edge: reached only this close (and never skipped)
-- Points looked ahead for one that is reached already.
local REMOTE_DRIVE_LOOKAHEAD = 4
local REMOTE_DRIVE_SKIP = 10.0        -- metres: a first point this near and off the nose is skipped for the next one
local REMOTE_DRIVE_ORBIT = 8.0        -- metres: moving this near a point without reaching it...
local REMOTE_DRIVE_ORBIT_TIME = 6.0   -- ...for this long is circling it
local REMOTE_DRIVE_HULL = 3.5        -- metres from the vehicle's origin a clear-line check starts (outside its hull)
local REMOTE_DRIVE_STALL_SPEED = 0.8 -- m/s: slower than this with the throttle on counts as standing
local REMOTE_DRIVE_STALL_TIME = 3.0  -- seconds standing before the vehicle backs up
local REMOTE_DRIVE_REVERSE_MAX = 4.0 -- seconds of backing up at most per attempt
local REMOTE_DRIVE_REVERSE_DONE_DOT = 0.5 -- the point is this far ahead (60 degrees): stop backing up

-- Traffic: every vehicle's position, heading and speed, scanned once per TRAFFIC_SCAN for all drivers.
local m_Traffic = { At = -10.0, List = {} }
local TRAFFIC_SCAN = 0.5
local function _Traffic(p_Now)
	if p_Now - m_Traffic.At < TRAFFIC_SCAN then return m_Traffic.List end
	m_Traffic.At = p_Now
	local s_List = {}
	local s_Ok = pcall(function()
		local s_Iterator = EntityManager:GetIterator('ServerVehicleEntity')
		local s_Entity = s_Iterator:Next()
		while s_Entity ~= nil do
			local s_C = ControllableEntity(s_Entity)
			local s_T = s_C.transform
			local s_V = PhysicsEntity(s_Entity).velocity
			s_List[#s_List + 1] = { Id = s_Entity.instanceId, X = s_T.trans.x, Z = s_T.trans.z, Fx = s_T.forward.x, Fz = s_T.forward.z,
				Speed = math.sqrt(s_V.x * s_V.x + s_V.z * s_V.z) }
			s_Entity = s_Iterator:Next()
		end
	end)
	if s_Ok then m_Traffic.List = s_List end
	return m_Traffic.List
end

---Driven by the debug-server (Debug/BotWalker.lua, command drive): along the points it was given, to the last one. No
---obstacle handling: where the vehicle gets stuck is the answer.
---@param p_Bot Bot
function VehicleMovement:_UpdateRemoteDrive(p_Bot)
	local s_Vehicle = p_Bot.m_Player.controlledControllable
	if s_Vehicle == nil then
		return
	end
	local s_Here = s_Vehicle.transform.trans
	local s_Points = p_Bot._FollowWayPoints
	-- The last of the next few points that is reached: the ones before it were passed (a curve cut short; else the
	-- vehicle turned back to them on a slope and stayed there, XP3_Alborz).
	local s_Passed = 0
	for l_Index = 1, math.min(#s_Points, REMOTE_DRIVE_LOOKAHEAD) do
		local s_Position = s_Points[l_Index].Position
		-- on a narrow edge (bake clearance under 2 m, the route point carries Narrow) the line is held tighter: a
		-- 4 m reach cut the bridge chicane's curve into the hesco block (attempt 79, stuck at (-45,150,-274))
		local s_Reach = (s_Points[l_Index].Narrow ~= nil or s_Points[l_Index].Tight) and REMOTE_DRIVE_REACHED_NARROW or REMOTE_DRIVE_REACHED
		if (s_Position.x - s_Here.x) ^ 2 + (s_Position.z - s_Here.z) ^ 2 <= s_Reach ^ 2 then
			s_Passed = l_Index
		end
	end
	for _ = 1, s_Passed do
		table.remove(s_Points, 1)
	end
	local s_Forward = s_Vehicle.transform.forward
	local function dotTo(p_Point)
		local s_Dx, s_Dz = p_Point.Position.x - s_Here.x, p_Point.Position.z - s_Here.z
		local s_Len = math.sqrt(s_Dx * s_Dx + s_Dz * s_Dz)
		return (s_Len > 0.01) and (s_Dx * s_Forward.x + s_Dz * s_Forward.z) / s_Len or 1.0, s_Len
	end
	-- A near first point far off the nose with the next one ahead: skip it (a parked vehicle's first route
	-- point sat 5 m away at 74 degrees; the wheels never got round to it, measured at the RU main).
	-- Only when the straight line to the next one is clear: the first point is often a corner the bake placed to go
	-- round something, and skipping it cut straight into hesco barriers on the RU bridge and a house pillar
	-- (attempt 59). One ray 1 m up from past the hull to the next point; no ray possible = skip as before.
	local function clearTo(p_Point)
		local s_Dx, s_Dz = p_Point.Position.x - s_Here.x, p_Point.Position.z - s_Here.z
		local s_Len = math.sqrt(s_Dx * s_Dx + s_Dz * s_Dz)
		if s_Len <= REMOTE_DRIVE_HULL then return true end
		local s_Ok, s_Hits = pcall(function()
			return RaycastManager:CollisionRaycast(
				Vec3(s_Here.x + s_Dx / s_Len * REMOTE_DRIVE_HULL, s_Here.y + 1.0, s_Here.z + s_Dz / s_Len * REMOTE_DRIVE_HULL),
				Vec3(p_Point.Position.x, p_Point.Position.y + 1.0, p_Point.Position.z), 1, 0,
				RayCastFlags.DontCheckWater | RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll)
		end)
		return not s_Ok or s_Hits == nil or #s_Hits == 0
	end
	while #s_Points >= 2 do
		local s_Dot1, s_Len1 = dotTo(s_Points[1])
		local s_Dot2 = dotTo(s_Points[2])
		if s_Len1 < REMOTE_DRIVE_SKIP and s_Dot1 < 0.3 and s_Dot2 > s_Dot1 + 0.2 and s_Points[1].Narrow == nil and not s_Points[1].Tight and clearTo(s_Points[2]) then
			table.remove(s_Points, 1)
		else
			break
		end
	end
	if #s_Points == 0 then
		p_Bot._TargetPoint = nil
		p_Bot._NextTargetPoint = nil
		p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.NoMovement
		p_Bot._RemoteStallSince = nil
		return
	end
	p_Bot._TargetPoint = s_Points[1]
	p_Bot._NextTargetPoint = s_Points[2]
	p_Bot.m_ActiveSpeedValue = s_Points[1].SpeedMode
	-- A bot that has only ever been remote-commanded since its spawn is still in Standstill (Bot:ResetVars), and
	-- UpdateSpeedOfMovementVehicle gives Standstill no throttle at all: the vehicle faced its point at 0.0 m/s
	-- with the throttle "requested" (measured on every stall of two runs). Driving a remote route is Paths.
	if p_Bot.m_ActiveMoveMode == BotMoveModes.Standstill then
		p_Bot.m_ActiveMoveMode = BotMoveModes.Paths
	end
	-- A wheeled vehicle standing with the point far off its nose cannot turn on the spot (a Humvee crept at
	-- 0.1 m/s for a minute, steering locked): back up and swing round until the point is in the front half.
	-- The same when it stands against something with the throttle on (the raycast showed a hit 1 m ahead
	-- at the RU main): back up for a moment, then try again; alternating gets it out of a parking bay.
	local s_Now = Utilities:GetTime()
	local s_Dot, s_Length = dotTo(s_Points[1])
	local s_Velocity = PhysicsEntity(s_Vehicle).velocity
	local s_Speed = math.sqrt(s_Velocity.x * s_Velocity.x + s_Velocity.z * s_Velocity.z)
	-- Circling a point: near it and moving, but never within the reach radius (attempt 62: a transport orbited a
	-- point 6 m to its side at 3-4 m/s, its turning circle too wide). After REMOTE_DRIVE_ORBIT_TIME it counts as
	-- passed, when the line on to the next point is clear (or it was the last point).
	if s_Length < REMOTE_DRIVE_ORBIT and s_Speed > 1.0 then
		if p_Bot._RemoteOrbitPoint ~= s_Points[1] then p_Bot._RemoteOrbitPoint, p_Bot._RemoteOrbitSince = s_Points[1], s_Now end
		if s_Now - p_Bot._RemoteOrbitSince > REMOTE_DRIVE_ORBIT_TIME and (#s_Points == 1 or clearTo(s_Points[2])) then
			table.remove(s_Points, 1)
			p_Bot._RemoteOrbitPoint = nil
			if #s_Points == 0 then
				p_Bot._TargetPoint = nil
				p_Bot._NextTargetPoint = nil
				p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.NoMovement
				p_Bot._RemoteStallSince = nil
				return
			end
			p_Bot._TargetPoint = s_Points[1]
			p_Bot._NextTargetPoint = s_Points[2]
			p_Bot.m_ActiveSpeedValue = s_Points[1].SpeedMode
			s_Dot, s_Length = dotTo(s_Points[1])
		end
	else
		p_Bot._RemoteOrbitPoint = nil
	end
	-- Speed for the corner ahead (the drivability sweep, 2026-12-10: most transport failures were >= 90 degree
	-- corners taken at sprint, 10-17 m/s, then an overshoot the recovery could not undo; and 15-20 m/s down
	-- slopes into the canal). The turn at the next point sets a cap; the driver brakes once within braking distance.
	local s_Cap = REMOTE_DRIVE_MAX_SPEED
	if s_Points[2] ~= nil and s_Length > 0.5 then
		local s_P1, s_P2 = s_Points[1].Position, s_Points[2].Position
		local s_Ax, s_Az = s_P1.x - s_Here.x, s_P1.z - s_Here.z
		local s_Bx, s_Bz = s_P2.x - s_P1.x, s_P2.z - s_P1.z
		local s_La, s_Lb = math.sqrt(s_Ax * s_Ax + s_Az * s_Az), math.sqrt(s_Bx * s_Bx + s_Bz * s_Bz)
		if s_La > 0.1 and s_Lb > 0.1 then
			local s_Cos = math.max(-1.0, math.min(1.0, (s_Ax * s_Bx + s_Az * s_Bz) / (s_La * s_Lb)))
			local s_Turn = math.deg(math.acos(s_Cos))
			local s_Corner = (s_Turn > 100 and 4.0) or (s_Turn > 60 and 6.0) or (s_Turn > 30 and 9.0) or nil
			if s_Corner ~= nil and s_Speed > s_Corner
				and s_Length < (s_Speed * s_Speed - s_Corner * s_Corner) / (2.0 * REMOTE_DRIVE_DECEL) + 4.0 then
				s_Cap = math.min(s_Cap, s_Corner)
			end
		end
	end
	if s_Points[1].Narrow ~= nil or s_Points[1].Tight then s_Cap = math.min(s_Cap, REMOTE_DRIVE_NARROW_SPEED) end
	-- a teammate on foot in the path: brake (the nose rays skip characters, so nothing else sees infantry), then
	-- after REMOTE_DRIVE_YIELD_WAIT creep on at REMOTE_DRIVE_CREEP so a soldier standing still cannot hold the vehicle
	local s_Now0 = Utilities:GetTime()
	if s_Now0 - (p_Bot._RemoteYieldCheckAt or -10.0) > 0.25 then
		p_Bot._RemoteYieldCheckAt = s_Now0
		p_Bot._RemoteYieldBlocked = false
		p_Bot._RemoteYieldClose = false
		local s_Forward0 = s_Vehicle.transform.forward
		-- look as far ahead as the vehicle needs to stop (attempt 85: 3 friendly roadkills with an 8 m look-ahead,
		-- while 14 m/s needs ~24 m), plus a margin
		local s_YieldAhead = math.max(REMOTE_DRIVE_YIELD_AHEAD, s_Speed * s_Speed / (2.0 * REMOTE_DRIVE_DECEL) + 4.0)
		local s_Team = p_Bot.m_Player.teamId
		for _, l_Player in pairs(PlayerManager:GetPlayers()) do
			local s_Soldier = l_Player.soldier
			if l_Player.teamId == s_Team and s_Soldier ~= nil and l_Player ~= p_Bot.m_Player
				and (l_Player.controlledControllable == nil or l_Player.controlledControllable == s_Soldier) then
				local s_Pos = s_Soldier.worldTransform.trans
				local s_Dx, s_Dz = s_Pos.x - s_Here.x, s_Pos.z - s_Here.z
				local s_Ahead = s_Dx * s_Forward0.x + s_Dz * s_Forward0.z
				local s_Side = math.abs(s_Dx * s_Forward0.z - s_Dz * s_Forward0.x)
				if s_Ahead > 0.0 and s_Ahead < s_YieldAhead and s_Side < REMOTE_DRIVE_YIELD_SIDE then
					p_Bot._RemoteYieldBlocked = true
					-- right at the nose: never creep on, whatever the wait
					if s_Ahead < REMOTE_DRIVE_YIELD_CLOSE then p_Bot._RemoteYieldClose = true end
				end
			end
		end
		if p_Bot._RemoteYieldBlocked then
			p_Bot._RemoteYieldSince = p_Bot._RemoteYieldSince or s_Now0
		else
			p_Bot._RemoteYieldSince = nil
		end
	end
	if p_Bot._RemoteYieldBlocked then
		s_Cap = math.min(s_Cap, (p_Bot._RemoteYieldClose or s_Now0 - (p_Bot._RemoteYieldSince or s_Now0) < REMOTE_DRIVE_YIELD_WAIT) and 0.0 or REMOTE_DRIVE_CREEP)
	end
	-- other MOVING vehicles in our lane ahead (parked ones are the route's and the wreck logic's business):
	-- following = keep distance and do not outrun it; head-on = the vehicle with the higher id stops and lets the
	-- other pass (then creeps after REMOTE_DRIVE_YIELD_WAIT), the other slows; crossing = wait when close
	local s_MyId = nil
	pcall(function() s_MyId = s_Vehicle.instanceId end)
	local s_Fw = s_Vehicle.transform.forward
	local s_Traffic = nil
	for _, l_V in ipairs(_Traffic(s_Now0)) do
		if l_V.Id ~= s_MyId and l_V.Speed > 1.0 then
			local s_Dx, s_Dz = l_V.X - s_Here.x, l_V.Z - s_Here.z
			local s_Ahead = s_Dx * s_Fw.x + s_Dz * s_Fw.z
			local s_Side = math.abs(s_Dx * s_Fw.z - s_Dz * s_Fw.x)
			if s_Ahead > 0.0 and s_Ahead < REMOTE_DRIVE_TRAFFIC_AHEAD and s_Side < REMOTE_DRIVE_TRAFFIC_SIDE then
				local s_Heading = l_V.Fx * s_Fw.x + l_V.Fz * s_Fw.z
				local s_Limit
				if s_Heading > 0.5 then
					-- following: stop when close, else no faster than it
					s_Limit = (s_Ahead < REMOTE_DRIVE_FOLLOW_GAP) and 0.0 or math.max(0.0, l_V.Speed - 0.5)
				elseif s_Heading < -0.5 then
					-- head-on: one gives way
					s_Limit = ((s_MyId or 0) > l_V.Id) and 0.0 or REMOTE_DRIVE_PASS_SPEED
					if s_Limit == 0.0 then s_Traffic = 'yield' end
				else
					-- crossing our line
					s_Limit = (s_Ahead < REMOTE_DRIVE_FOLLOW_GAP) and 0.0 or REMOTE_DRIVE_PASS_SPEED
				end
				s_Cap = math.min(s_Cap, s_Limit)
			end
		end
	end
	if s_Traffic == 'yield' then
		p_Bot._RemoteTrafficSince = p_Bot._RemoteTrafficSince or s_Now0
		if s_Now0 - p_Bot._RemoteTrafficSince > REMOTE_DRIVE_YIELD_WAIT and s_Cap == 0.0 then s_Cap = REMOTE_DRIVE_CREEP end
	else
		p_Bot._RemoteTrafficSince = nil
	end
	p_Bot._RemoteSpeedCap = s_Cap
	p_Bot._RemoteSpeed = s_Speed
	-- The point behind and room ahead: a forward U-turn at full lock (the vehicles turn well going forward,
	-- 6 m/s measured; backing along a route they do at 1-2 m/s and keep the point behind). Only a blocked nose
	-- (a body within 6 m straight ahead, checked twice a second) or standing still makes the vehicle back up.
	if s_Length > 1.0 and s_Dot < -0.1 and s_Speed < 2.0 and p_Bot._RemoteReverseUntil == nil then
		if s_Now - (p_Bot._RemoteNoseCheckAt or -10.0) > 0.5 then
			p_Bot._RemoteNoseCheckAt = s_Now
			local s_Ok, s_Hits = pcall(function()
				local s_From = Vec3(s_Here.x + s_Forward.x * 3.5, s_Here.y + 0.5, s_Here.z + s_Forward.z * 3.5)
				local s_To = Vec3(s_Here.x + s_Forward.x * 9.0, s_Here.y + 0.5, s_Here.z + s_Forward.z * 9.0)
				return RaycastManager:CollisionRaycast(s_From, s_To, 1, 0, RayCastFlags.DontCheckWater | RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll)
			end)
			-- a face the vehicle can drive on (|normal.y| >= 0.6: the overpass ramp at the US main read as a wall
			-- 2 m up and sent a Humvee backing off it for a whole round) is no obstacle
			p_Bot._RemoteNoseBlocked = s_Ok and s_Hits ~= nil and #s_Hits > 0 and not (s_Hits[1].normal ~= nil and math.abs(s_Hits[1].normal.y) >= 0.6)
		end
		if p_Bot._RemoteNoseBlocked then
			p_Bot._RemoteReverseUntil = s_Now + REMOTE_DRIVE_REVERSE_MAX
			p_Bot._RemoteReverseSteer = true
			p_Bot._RemoteReverseTurn = -(p_Bot._RemoteReverseTurn or -1)
		end
	end
	if p_Bot._RemoteReverseUntil == nil then
		-- standing (or crawling at full steering lock) with the throttle on: the point is beside the parking bay
		-- (measured: 5-9 m away at 73-86 degrees, yaw +-1.0, 0.6 m/s), so back out until it is ahead
		if s_Speed < REMOTE_DRIVE_STALL_SPEED then
			p_Bot._RemoteStallSince = p_Bot._RemoteStallSince or s_Now
			if s_Now - p_Bot._RemoteStallSince > REMOTE_DRIVE_STALL_TIME then
				p_Bot._RemoteReverseUntil = s_Now + REMOTE_DRIVE_REVERSE_MAX
				-- backing up to get the point ahead (steer), or straight back from an obstacle ahead (full time)
				p_Bot._RemoteReverseSteer = s_Dot < REMOTE_DRIVE_REVERSE_DONE_DOT
				-- alternate the side the nose swings to on repeated attempts (a bay wall on one side)
				p_Bot._RemoteReverseTurn = -(p_Bot._RemoteReverseTurn or -1)
				p_Bot._RemoteStallSince = nil
				p_Bot._RemoteReversals = (p_Bot._RemoteReversals or 0) + 1
			end
		else
			p_Bot._RemoteStallSince = nil
			p_Bot._RemoteReversals = 0
		end
	end
	if p_Bot._RemoteReverseUntil ~= nil then
		-- reverse ends early once the point is within 60 degrees of the nose (a full reverse would overshoot)
		local s_Done = p_Bot._RemoteReverseSteer and s_Dot > REMOTE_DRIVE_REVERSE_DONE_DOT and s_Now > p_Bot._RemoteReverseUntil - REMOTE_DRIVE_REVERSE_MAX + 0.8
		-- the point still lies behind and the vehicle is moving: keep backing towards it (a LAV parked nose-in
		-- had its first point 12 m behind; the mirrored steering brings the nose round on the way)
		if p_Bot._RemoteReverseSteer and s_Dot < -0.3 and s_Speed > 0.3 and s_Now >= p_Bot._RemoteReverseUntil - 1.0 then
			p_Bot._RemoteReverseUntil = s_Now + 1.0
		end
		if s_Now < p_Bot._RemoteReverseUntil and not s_Done then
			p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.Backwards
		else
			p_Bot._RemoteReverseUntil = nil
		end
	end
end

---Driving in the zone of the objective, on its vehicle-network: from point to point, standing a moment at each. A
---vehicle that doesn't get along reverses, after a few times it takes another way (Bot:_ZoneGiveUpConnection).
---@param p_DeltaTime number
---@param p_Bot Bot
---@return boolean true while the vehicle is in the zone
function VehicleMovement:_UpdateZoneMovementVehicle(p_DeltaTime, p_Bot)
	local s_State = p_Bot.m_Zone
	local s_Vehicle = p_Bot.m_Player.controlledControllable
	if s_State == nil or s_Vehicle == nil then
		return false
	end

	-- New objective: out over the vehicle-junction that suits it best. Without objective the vehicle stays.
	if p_Bot._Objective ~= s_State.Objective and s_State.Exit == nil then
		if p_Bot._Objective == '' then
			s_State.Objective = ''
		else
			local s_Exit = p_Bot:_ZoneBestExit(p_Bot._Objective)
			if s_Exit == nil then
				p_Bot:_LeaveZone(nil)
				return false
			end
			p_Bot:_ZoneRouteToExit(s_Exit)
		end
	end

	-- The fast update switched to the next target already.
	local s_Following = s_State.Targets[s_State.Step + 1]
	if s_Following ~= nil and p_Bot._TargetPoint == s_Following then
		s_State.Step = s_State.Step + 1
	end

	local s_Target = s_State.Targets[s_State.Step]
	if s_Target == nil then
		if s_State.Exit ~= nil then
			p_Bot:_LeaveZone(s_State.Exit)
			return false
		end
		if s_State.Wait > 0.0 then
			s_State.Waiting = true
			s_State.Wait = s_State.Wait - p_DeltaTime
			p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.NoMovement
			p_Bot._TargetPoint = nil
			return true
		end
		p_Bot:_ZoneNewGoal()
		return true
	end

	s_State.Waiting = false
	p_Bot._TargetPoint = s_Target
	p_Bot._NextTargetPoint = s_State.Targets[s_State.Step + 1]

	if s_State.Reverse > 0.0 then
		s_State.Reverse = s_State.Reverse - p_DeltaTime
		p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.Backwards
		return true
	end

	if s_Target.Flags & NavZoneFlags.InZone ~= 0 then
		p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.Normal
	else
		p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.Sprint
	end

	local s_Position = s_Vehicle.transform.trans
	local s_DeltaX = s_Target.Position.x - s_Position.x
	local s_DeltaZ = s_Target.Position.z - s_Position.z
	local s_Distance = math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ)

	if s_Distance < VEHICLE_ZONE_REACH and math.abs(s_Target.Position.y - s_Position.y) < VEHICLE_ZONE_REACH_HEIGHT then
		if s_Target.Point ~= nil then
			s_State.Point = s_Target.Point
		end
		s_State.Step = s_State.Step + 1
		s_State.Progress = math.huge
		s_State.Stuck = 0.0
		s_State.Fails = 0
		s_State.Reverses = 0
		return true
	end

	if s_Distance < s_State.Progress - VEHICLE_ZONE_MIN_PROGRESS then
		s_State.Progress = s_Distance
		s_State.Stuck = 0.0
	else
		s_State.Stuck = s_State.Stuck + p_DeltaTime
	end

	if s_State.Stuck > VEHICLE_ZONE_STUCK_TIME then
		s_State.Stuck = 0.0
		s_State.Progress = math.huge
		s_State.Reverses = s_State.Reverses + 1
		if s_State.Reverses >= VEHICLE_ZONE_REVERSES then
			s_State.Reverses = 0
			if p_Bot:_ZoneGiveUpConnection(s_Position, s_Target.Position) then
				return false
			end
		else
			s_State.Reverse = VEHICLE_ZONE_REVERSE_TIME
		end
	end

	return true
end

---@param p_Bot Bot
function VehicleMovement:UpdateShootMovementVehicle(p_Bot)
	p_Bot.m_ActiveSpeedValue = BotMoveSpeeds.NoMovement -- No movement while attacking in vehicles.
end

---@param p_DeltaTime number
---@param p_Bot Bot
---@param p_Attacking boolean
function VehicleMovement:UpdateSpeedOfMovementVehicle(p_DeltaTime, p_Bot, p_Attacking)
	if p_Bot._VehicleWaitTimer > 0.0 then
		return
	end
	local s_Soldier = p_Bot.m_Player.soldier
	if s_Soldier == nil then
		return
	end

	if s_Soldier.pose ~= CharacterPoseType.CharacterPoseType_Stand then
		s_Soldier:SetPose(CharacterPoseType.CharacterPoseType_Stand, true, true)
	end

	if m_Vehicles:IsNotVehicleTerrain(p_Bot.m_ActiveVehicle, VehicleTerrains.Air) then -- Air-Vehicles are handled in the yaw-function.
		-- Additional movement.
		local s_SpeedVal = 0

		if p_Bot.m_ActiveMoveMode ~= BotMoveModes.Standstill then
			-- Limit speed if full steering active (a remote drive keeps Normal: wheels need way to turn).
			if p_Bot._FullVehicleSteering and p_Bot.m_ActiveSpeedValue >= BotMoveSpeeds.Normal then
				p_Bot.m_ActiveSpeedValue = p_Bot._RemoteWalk ~= nil and BotMoveSpeeds.Normal or BotMoveSpeeds.SlowCrouch
			end

			-- Normal values.
			if p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.VerySlowProne then
				s_SpeedVal = 0.25
			elseif p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.SlowCrouch then
				s_SpeedVal = 0.5
			elseif p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.Normal then
				s_SpeedVal = 0.8
			elseif p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.Sprint then
				s_SpeedVal = 1.0
			elseif p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.Backwards then
				s_SpeedVal = -0.7
			end

			-- Reduce speed while attacking
			if p_Attacking then
				s_SpeedVal = s_SpeedVal * Config.SpeedFactorVehicleAttack
			end
		end

		-- Movent speed.
		if p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.Backwards then
			-- A car reverses on the brake axis; armour (tank, IFV, AA, amtrac) sat at 0.0 m/s with brake 0.7 and
			-- reversed only on a negative throttle (XP1_001 LAV-25 / BTR, measured).
			if m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.Tank) or m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.IFV)
				or m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.AntiAir) or m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.AMTRAC) then
				p_Bot:_SetInput(EntryInputActionEnum.EIAThrottle, s_SpeedVal)
				p_Bot:_SetInput(EntryInputActionEnum.EIABrake, -s_SpeedVal)
			else
				p_Bot:_SetInput(EntryInputActionEnum.EIABrake, -s_SpeedVal)
			end
		elseif p_Bot.m_ActiveSpeedValue ~= BotMoveSpeeds.NoMovement then
			p_Bot._BrakeTimer = 0.7
			if p_Bot._RemoteWalk ~= nil and p_Bot._RemoteSpeedCap ~= nil and (p_Bot._RemoteSpeed or 0) > p_Bot._RemoteSpeedCap then
				-- a remote drive over its corner / narrow / top speed cap: off the throttle and on the brake
				p_Bot:_SetInput(EntryInputActionEnum.EIAThrottle, 0.0)
				p_Bot:_SetInput(EntryInputActionEnum.EIABrake, 1.0)
			else
				p_Bot:_SetInput(EntryInputActionEnum.EIAThrottle, s_SpeedVal)
			end
		else
			if p_Bot._BrakeTimer > 0.0 then
				p_Bot:_SetInput(EntryInputActionEnum.EIABrake, 1)
			end

			p_Bot._BrakeTimer = p_Bot._BrakeTimer - p_DeltaTime
		end
	end
end

---@param p_Bot Bot
function VehicleMovement:UpdateTargetMovementVehicle(p_Bot, p_DeltaTime)
	if p_Bot._TargetPoint ~= nil then
		local s_VehiclePos = p_Bot.m_Player.controlledControllable.transform.trans
		local s_Distance = s_VehiclePos:Distance(p_Bot._TargetPoint.Position)

		if s_Distance < 3.0 then
			p_Bot._TargetPoint = p_Bot._NextTargetPoint

			if p_Bot._TargetPoint == nil then
				return
			end
		end

		local s_TargetPos = p_Bot._TargetPoint.Position
		local s_DifferenceY = s_TargetPos.z - s_VehiclePos.z
		local s_DifferenceX = s_TargetPos.x - s_VehiclePos.x
		if p_Bot._VehicleWaitTimer > 0.0 or s_DifferenceX ^ 2 + s_DifferenceY ^ 2 < VEHICLE_STEER_MIN_DISTANCE ^ 2 then
			-- Waiting for passengers, or the point is (nearly) under the vehicle (the first one of a path at its spawn):
			-- its direction is any, a tank turned on the spot towards it. Keep the heading.
			local s_Forward = p_Bot.m_Player.controlledControllable.transform.forward
			s_DifferenceY = s_Forward.z
			s_DifferenceX = s_Forward.x
		end
		local s_AtanDzDx = math.atan(s_DifferenceY, s_DifferenceX)
		local s_Yaw = (s_AtanDzDx > math.pi / 2) and (s_AtanDzDx - math.pi / 2) or (s_AtanDzDx + 3 * math.pi / 2)
		-- Backing up (remote drive): with the wheels turned towards the point the rear goes there and the nose
		-- swings away. Mirror the steering about the current heading so the nose comes round to the point.
		if p_Bot._RemoteReverseUntil ~= nil then
			local s_Ok, s_Current = pcall(function()
				return -p_Bot.m_Player.controlledControllable.transform:ToQuatTransform(false).rotation:ToEuler().x
			end)
			if s_Ok and s_Current ~= nil then
				local s_Delta = s_Yaw - s_Current
				while s_Delta > math.pi do s_Delta = s_Delta - 2 * math.pi end
				while s_Delta < -math.pi do s_Delta = s_Delta + 2 * math.pi end
				-- straight behind: a mirrored delta of pi steers straight and the vehicle backs the whole route
				-- (BTR crews drove 150 m in reverse); turn hard to one side so the nose comes round
				if math.abs(s_Delta) > 2.6 then s_Delta = (p_Bot._RemoteReverseTurn or 1) * 1.2 end
				s_Yaw = s_Current - s_Delta
			end
		end
		p_Bot._TargetYaw = s_Yaw
		p_Bot._TargetYawMovementVehicle = s_Yaw
	end
end

---@param p_Bot Bot
---@param p_DeltaTime number
function VehicleMovement:UpdateVehicleLookAround(p_Bot, p_DeltaTime)
	-- Move around a little.
	if m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.Gunship) then
		p_Bot._VehicleLookAroundTimer = p_Bot._VehicleLookAroundTimer + p_DeltaTime

		local s_TargetPosition = p_Bot.m_Player.controlledControllable.transform.trans:Clone()
		local s_Forward = p_Bot.m_Player.controlledControllable.transform.left:Clone()
		s_TargetPosition = s_TargetPosition + (s_Forward * 100)
		s_TargetPosition.y = s_TargetPosition.y - 50
		local s_Waypoint = {
			Position = s_TargetPosition,
		}

		p_Bot._TargetPoint = s_Waypoint
	else
		if p_Bot._VehicleMovableId >= 0 then
			p_Bot:UpdateLookAroundGlance(p_DeltaTime, 1.9, 0.08)

			local s_Pos = p_Bot.m_Player.controlledControllable.transform.forward
			local s_AtanDzDx = math.atan(s_Pos.z, s_Pos.x)
			local s_Yaw = (s_AtanDzDx > math.pi / 2) and (s_AtanDzDx - math.pi / 2) or (s_AtanDzDx + 3 * math.pi / 2)
			s_Yaw = s_Yaw + p_Bot._LookAroundYawOffset

			if s_Yaw < 0.0 then
				s_Yaw = s_Yaw + (2 * math.pi)
			elseif s_Yaw > (2 * math.pi) then
				s_Yaw = s_Yaw - (2 * math.pi)
			end

			p_Bot._TargetYaw = s_Yaw
			p_Bot._TargetPitch = p_Bot._LookAroundPitch
		end
	end
end

function VehicleMovement:rotate_vector(v, axis, angle)
	local cos_theta = math.cos(angle)
	local sin_theta = math.sin(angle)
	local dot = v:Dot(axis)
	local cross = v:Cross(axis)
	return (v * cos_theta + cross * sin_theta + axis * dot * (1 - cos_theta)):Normalize()
end

---@param p_Bot Bot
---@param p_Attacking boolean
---@param p_IsStationaryLauncher boolean
---@param p_DeltaTime number
function VehicleMovement:UpdateYawVehicle(p_Bot, p_Attacking, p_IsStationaryLauncher, p_DeltaTime)
	local s_DeltaYaw = 0
	local s_DeltaPitch = 0
	local s_CorrectGunYaw = false

	local s_Pos = nil

	-- Every access of an engine object (input, controlledControllable, ...) allocates. Read each one once.
	local s_Player = p_Bot.m_Player
	local s_Input = p_Bot.m_Input
	local s_Vehicle = s_Player.controlledControllable
	local s_EntryId = s_Player.controlledEntryId

	if m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.Gunship) then
		local s_Transform = s_Vehicle.physicsEntityBase:GetPartTransform(p_Bot._VehicleMovableId):ToLinearTransform()

		-- now rotate corresponding to the gun-alignment
		-- now modify the orientation as needed
		local s_forward = s_Transform.forward
		local s_left = s_Transform.left
		local s_up = s_Transform.up

		local s_Corrections = m_Vehicles:GetRotationOffsets(p_Bot.m_ActiveVehicle, s_EntryId, p_Bot._ActiveVehicleWeaponSlot)
		local s_YawCorr = -s_Corrections.x + Debug.Vars[6]
		local s_PitchCorr = -s_Corrections.y + Debug.Vars[7]

		local s_NewForward = self:rotate_vector(s_forward, s_up, s_YawCorr)
		local s_NewLeft = self:rotate_vector(s_left, s_up, s_YawCorr)

		local s_AdjustedForward = self:rotate_vector(s_NewForward, s_NewLeft, s_PitchCorr)
		local s_AdjustedUp = self:rotate_vector(s_up, s_NewLeft, s_PitchCorr)

		local s_LinearTransformNew = LinearTransform(s_NewLeft, s_AdjustedUp, s_AdjustedForward, s_Transform.trans)

		local s_Direction = Vec3.zero
		if p_Attacking then
			s_DeltaYaw, s_DeltaPitch = m_Utilities:GetDeviationToTarget(s_LinearTransformNew, p_Bot._AttackPosition)
			s_Direction = p_Bot._AttackPosition - s_LinearTransformNew.trans
		elseif p_Bot._TargetPoint then
			s_DeltaYaw, s_DeltaPitch = m_Utilities:GetDeviationToTarget(s_LinearTransformNew, p_Bot._TargetPoint.Position)
			s_Direction = p_Bot._TargetPoint.Position - s_LinearTransformNew.trans
		end

		-- Intentionally NOT the atan - pi/2 convention used elsewhere: the gunship's gunner entries are oriented
		-- differently in the engine, and the raw atan(dz, dx) is what lines up in-game (verified; see B49).
		p_Bot._TargetYaw = math.atan(s_Direction.z, s_Direction.x)
		p_Bot._TargetPitch = 0.0
	else
		if not p_Attacking then
			if s_EntryId == 0 and not p_IsStationaryLauncher then
				local s_Euler = s_Vehicle.transform:ToQuatTransform(false).rotation:ToEuler()
				local s_Yaw = -s_Euler.x
				local s_Pitch = m_Utilities:GetPitchFromEuler(s_Euler)

				s_DeltaYaw = s_Yaw - p_Bot._TargetYaw
				s_DeltaPitch = s_Pitch - p_Bot._TargetPitch

				if p_Bot._VehicleMovableId >= 0 then
					s_Input:SetLevel(EntryInputActionEnum.EIAPitch, 0)
					local s_EulerGun = s_Vehicle.physicsEntityBase:GetPartTransform(p_Bot._VehicleMovableId).rotation:ToEuler()
					local s_DiffPos = s_Euler.x - s_EulerGun.x
					-- Prepare for moving gun back.
					p_Bot._LastVehicleYaw = s_Yaw

					if math.abs(s_DiffPos) > 0.08 then
						s_CorrectGunYaw = true
					end
				end
			else -- Passenger.
				if p_Bot._VehicleMovableId >= 0 then
					local s_Euler = s_Vehicle.physicsEntityBase:GetPartTransform(p_Bot._VehicleMovableId).rotation:ToEuler()
					local s_Yaw = -s_Euler.x
					local s_Pitch = m_Utilities:GetPitchFromEuler(s_Euler)

					s_DeltaPitch = s_Pitch - p_Bot._TargetPitch
					s_DeltaYaw = s_Yaw - p_Bot._TargetYaw
				end
			end
		else
			if p_Bot._VehicleMovableId >= 0 then
				local s_GunQuatTransform = s_Vehicle.physicsEntityBase:GetPartTransform(p_Bot._VehicleMovableId) --[[@as QuatTransform]]
				local s_Euler = s_GunQuatTransform.rotation:ToEuler()
				local s_Yaw = -s_Euler.x

				-- Compute the deviation in the gun's local frame. Turret/gun inputs rotate around the (tilted) vehicle axes,
				-- so comparing world yaw/pitch fails on slopes. Target direction is rebuilt from the world yaw/pitch
				-- (inverse of atan(dz, dx) - pi/2 used in VehicleAiming), which keeps the aim-error.
				local s_CosPitch = math.cos(p_Bot._TargetPitch)
				local s_GunTransform = s_GunQuatTransform:ToLinearTransform()
				s_DeltaYaw, s_DeltaPitch = m_Utilities:GetDeviationFromTransform(s_GunTransform,
					-math.sin(p_Bot._TargetYaw) * s_CosPitch, math.sin(p_Bot._TargetPitch), math.cos(p_Bot._TargetYaw) * s_CosPitch)
				-- The shot does not leave exactly along the part-forward (AimOffset = shot relative to part).
				local s_AimOffsetYaw, s_AimOffsetPitch = m_Vehicles:GetAimOffsets(p_Bot.m_ActiveVehicle, s_EntryId, p_Bot._ActiveVehicleWeaponSlot)
				s_DeltaYaw = s_DeltaYaw - s_AimOffsetYaw
				s_DeltaPitch = s_DeltaPitch - s_AimOffsetPitch

				-- Detect direction for moving gun back.
				local s_GunDeltaYaw = s_Yaw - p_Bot._LastVehicleYaw

				if s_GunDeltaYaw > math.pi then
					s_GunDeltaYaw = s_GunDeltaYaw - 2 * math.pi
				elseif s_GunDeltaYaw < -math.pi then
					s_GunDeltaYaw = s_GunDeltaYaw + 2 * math.pi
				end

				if s_GunDeltaYaw > 0 then
					p_Bot._VehicleDirBackPositive = false
				else
					p_Bot._VehicleDirBackPositive = true
				end
			elseif m_Vehicles:IsAirVehicle(p_Bot.m_ActiveVehicle) and s_EntryId == 0 then
				local s_Yaw, s_Pitch = m_Utilities:GetYawPitchRoll(s_Vehicle.transform)

				s_DeltaPitch = s_Pitch - p_Bot._TargetPitch
				s_DeltaYaw = s_Yaw - p_Bot._TargetYaw
			end
		end
	end

	if s_DeltaYaw > (math.pi + 0.2) then
		s_DeltaYaw = s_DeltaYaw - 2 * math.pi
	elseif s_DeltaYaw < -(math.pi + 0.2) then
		s_DeltaYaw = s_DeltaYaw + 2 * math.pi
	end

	local s_AbsDeltaYaw = math.abs(s_DeltaYaw)
	local s_AbsDeltaPitch = math.abs(s_DeltaPitch)

	s_Input.authoritativeAimingYaw = p_Bot._TargetYaw -- Always set yaw to let the FOV work.

	local s_TargetRangeForShooting = 0.15
	if s_AbsDeltaYaw < s_TargetRangeForShooting then
		p_Bot._FullVehicleSteering = false
		if p_Attacking and s_AbsDeltaPitch < s_TargetRangeForShooting then
			p_Bot._VehicleReadyToShoot = true
		end
	else
		p_Bot._FullVehicleSteering = true
		p_Bot._VehicleReadyToShoot = false
	end

	if not p_Attacking then
		if s_EntryId == 0 and not p_IsStationaryLauncher then -- Driver.
			local s_Output = p_Bot._Pid_Drv_Yaw:Update(s_DeltaYaw, p_DeltaTime)

			if p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.Backwards then
				s_Input:SetLevel(EntryInputActionEnum.EIAYaw, s_Output)
			else
				s_Input:SetLevel(EntryInputActionEnum.EIAYaw, -s_Output)
			end

			if s_CorrectGunYaw then
				if p_Bot._VehicleDirBackPositive then
					s_Input:SetLevel(EntryInputActionEnum.EIARoll, 1)
				else
					s_Input:SetLevel(EntryInputActionEnum.EIARoll, -1)
				end
			else
				s_Input:SetLevel(EntryInputActionEnum.EIARoll, 0)
			end
		else -- Passenger.
			if p_Bot._VehicleMovableId >= 0 then
				local s_Output = p_Bot._Pid_Att_Yaw:Update(s_DeltaYaw, p_DeltaTime)
				s_Input:SetLevel(EntryInputActionEnum.EIARoll, -s_Output)

				s_Output = p_Bot._Pid_Att_Pitch:Update(s_DeltaPitch, p_DeltaTime)
				s_Input:SetLevel(EntryInputActionEnum.EIAPitch, -s_Output)
			end
		end
	else -- Attacking.
		-- Yaw
		local s_Output = p_Bot._Pid_Att_Yaw:Update(s_DeltaYaw, p_DeltaTime)

		if p_Bot._VehicleMoveWhileShooting and s_EntryId == 0 and not p_IsStationaryLauncher then -- Driver
			s_Pos = s_Vehicle.transform.forward
			local s_AtanDzDx = math.atan(s_Pos.z, s_Pos.x)
			local s_Yaw = (s_AtanDzDx > math.pi / 2) and (s_AtanDzDx - math.pi / 2) or (s_AtanDzDx + 3 * math.pi / 2)
			local s_DeltaYawDriving = s_Yaw - p_Bot._TargetYawMovementVehicle

			if s_DeltaYawDriving > (math.pi + 0.2) then
				s_DeltaYawDriving = s_DeltaYawDriving - 2 * math.pi
			elseif s_DeltaYawDriving < -(math.pi + 0.2) then
				s_DeltaYawDriving = s_DeltaYawDriving + 2 * math.pi
			end

			local s_OutputDriving = p_Bot._Pid_Drv_Yaw:Update(s_DeltaYawDriving, p_DeltaTime)

			if p_Bot.m_ActiveSpeedValue == BotMoveSpeeds.Backwards then
				s_Input:SetLevel(EntryInputActionEnum.EIAYaw, s_OutputDriving)
			else
				s_Input:SetLevel(EntryInputActionEnum.EIAYaw, -s_OutputDriving)
			end
		else
			if m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.StationaryAA) then
				s_Input:SetLevel(EntryInputActionEnum.EIAYaw, -s_Output) -- Doubles the output of stationary AA → faster turret.
			else
				s_Input:SetLevel(EntryInputActionEnum.EIAYaw, 0)
			end
		end

		s_Input:SetLevel(EntryInputActionEnum.EIARoll, -s_Output)

		-- Pitch.
		s_Output = p_Bot._Pid_Att_Pitch:Update(s_DeltaPitch, p_DeltaTime)
		s_Input:SetLevel(EntryInputActionEnum.EIAPitch, -s_Output)
	end
end

if g_VehicleMovement == nil then
	---@type VehicleMovement
	g_VehicleMovement = VehicleMovement()
end

return g_VehicleMovement
