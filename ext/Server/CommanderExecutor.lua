---@class CommanderExecutor
---@overload fun():CommanderExecutor
CommanderExecutor = class('CommanderExecutor')

-- Carries out orders that another mod hands to fun-bots: move a squad or a single bot somewhere, hold,
-- let go again. Written for rm-commander (a browser top-down commander synced through SpacetimeDB),
-- but it only speaks a small event protocol, so any mod can drive the bots the same way:
--
--   in   Events:Dispatch('RMCommander:Order', order)
--          order = { id, team, targetKind = 'squad'|'unit', targetId = squadId|playerId,
--                    kind = 'move'|'attack'|'defend'|'regroup'|'hold'|'release', x, y, z, targetRef }
--        Events:Dispatch('RMCommander:OrderCancel', id)
--   out  Events:Dispatch('RMCommander:OrderStatus', id, 'executing'|'done'|'failed', note)
--        Events:Dispatch('RMCommander:UnitOrder', playerId, orderId)   -- 0 when the bot is free again
--
-- How a bot is moved: the same remote walk the debug bot-walker uses. A route over the nav-mesh
-- (NavZones A*) to the point goes into _FollowWayPoints and _RemoteWalk marks the bot as remote-
-- controlled, which takes it off its path/objective movement and out of the GameDirector's stuck
-- handling. It keeps shooting on the way. Arrived, the empty way-point list makes it hold the spot
-- until the next order, a cancel or 'release' hands it back to its normal AI. A respawn clears
-- _RemoteWalk (ResetSpawnVars), so a dead bot simply drops out of its order.

---@type Logger
local m_Logger = Logger('CommanderExecutor', true)
---@type BotManager
local m_BotManager = require('BotManager')
local m_Vehicles = require('Vehicles')
---@type BotSpawner
local m_BotSpawner = require('BotSpawner')
---@type NavZones
local m_NavZones = require('NavZones')
---@type Utilities
local m_Utilities = require('__shared/Utilities')
---@type PluginManager
local m_PluginManager = require('PluginManager')

local UPDATE_INTERVAL = 0.25  -- seconds between progress checks
local END_RANGE = 3.0         -- metres: a bot this close to its end point has arrived
local SPREAD = 4.0            -- metres between bots around the target point
local STUCK_TIME = 8.0        -- seconds without 1 m of progress: the connection is given up and the bot rerouted
local MAX_REROUTES = 3        -- times a bot is routed around a blocked connection before it holds where it got to
local ORDER_TIMEOUT = 240.0   -- seconds before an order is reported with whatever arrived

local POSITIONAL = { move = true, attack = true, defend = true, regroup = true }

-- Let RealityMod spawn the bots' soldiers when it runs (see CommanderExecutor:__init).
local SPAWN_THROUGH_REALITYMOD = true

function CommanderExecutor:__init()
	---@type table<integer, table> orderId -> order state
	self.m_Orders = {}
	self.m_NextUpdate = 0.0

	Events:Subscribe('RMCommander:Order', self, self.OnOrder)
	Events:Subscribe('RMCommander:OrderCancel', self, self.OnCancel)
	Events:Subscribe('Level:Destroy', self, self.OnLevelDestroy)

	-- Spawning through RealityMod: while RM publishes its state (RMCommander:RMState, once a second) its
	-- CommanderSpawner is there to answer, so bot soldiers come out of RM's own spawn flow (kits, spawn
	-- points, magazines) instead of fun-bots'. Without RealityMod nothing changes.
	self.m_RMSeenAt = -1000.0
	self.m_SpawnFailures = {}
	Events:Subscribe('RMCommander:RMState', self, function(p_Self) p_Self.m_RMSeenAt = m_Utilities:GetTime() end)
	Events:Subscribe('RMCommander:SpawnBotResult', self, self.OnSpawnBotResult)
	m_PluginManager:AddHook('BotSpawner:SpawnExternally', function()
		return SPAWN_THROUGH_REALITYMOD and m_Utilities:GetTime() - self.m_RMSeenAt < 5.0
	end, 100)

	m_PluginManager:Register('commander-executor', self)
end

---PluginManager notify from BotSpawner: a bot waits for its soldier.
function CommanderExecutor:OnBotSpawnRequested(p_Bot)
	-- the kit is the bot's role in its squad (SquadLeaderAI); RealityMod applies its kit limits to it
	local s_Kit = g_SquadLeaderAI ~= nil and g_SquadLeaderAI:KitFor(p_Bot) or nil
	Events:Dispatch('RMCommander:SpawnBot', p_Bot.m_Player.id, s_Kit)
end


function CommanderExecutor:OnSpawnBotResult(p_PlayerId, p_Ok, p_Text)
	if p_Ok then
		-- RealityMod equipped the soldier, not fun-bots: read the real weapons (launcher slot, gadgets)
		local s_Bot = m_BotManager:GetBotById(math.tointeger(tonumber(p_PlayerId) or -1) or -1)
		if s_Bot ~= nil then
			local s_ReadOk, s_Summary = pcall(function() return m_BotSpawner:ReadWeaponsFromSoldier(s_Bot) end)
			if not s_ReadOk then m_Logger:Write('weapons read failed: ' .. tostring(s_Summary))
			else
				-- one line per distinct loadout (kits differ), not one per spawn
				self.m_WeaponsLogged = self.m_WeaponsLogged or {}
				local s_Kit = (g_CommanderAI ~= nil and g_CommanderAI:Kits()[s_Bot.m_Player.id]) or (g_SquadLeaderAI ~= nil and g_SquadLeaderAI:KitFor(s_Bot)) or '?'
				local s_Key = tostring(s_Kit) .. ' | ' .. tostring(s_Summary)
				if not self.m_WeaponsLogged[s_Key] then
					self.m_WeaponsLogged[s_Key] = true
					m_Logger:Write('weapons read from a RealityMod soldier (' .. tostring(s_Kit) .. '): ' .. tostring(s_Summary))
				end
			end
		end
		return
	end
	-- one log line per distinct refusal reason, not one per bot per retry
	if self.m_SpawnFailures[p_Text] then return end
	self.m_SpawnFailures[p_Text] = true
	m_Logger:Write('RealityMod refused a bot spawn: ' .. tostring(p_Text))
end

-- ─── Helpers ────────────────────────────────────────────────────────────────

local function _Status(p_Id, p_Status, p_Note)
	Events:Dispatch('RMCommander:OrderStatus', p_Id, p_Status, p_Note or '')
end

---Order ids cross the mod boundary as numbers that may arrive as floats (15.0): as a table key Lua turns
---15.0 into 15, in a string it stays "15.0". Normalise once, everywhere, or a bot tagged "rmc15.0" never
---matches its own order 15 again.
local function _Id(p_Id)
	local s_Number = tonumber(p_Id)
	if s_Number == nil then return nil end
	return math.tointeger(s_Number) or math.floor(s_Number)
end

local function _CommandId(p_OrderId)
	return 'rmc' .. string.format('%d', _Id(p_OrderId))
end

---Live bots an order is for, and how many bots it named before filtering out the dead.
---@return Bot[], integer
local function _BotsFor(p_Order)
	local s_Bots = {}
	if p_Order.targetKind == 'unit' then
		local s_Bot = m_BotManager:GetBotById(p_Order.targetId)
		if s_Bot ~= nil then s_Bots[1] = s_Bot end
	else
		for _, l_Bot in ipairs(m_BotManager:GetBots(p_Order.team)) do
			if l_Bot.m_Player ~= nil and l_Bot.m_Player.squadId == p_Order.targetId then
				s_Bots[#s_Bots + 1] = l_Bot
			end
		end
	end
	local s_Live = {}
	for _, l_Bot in ipairs(s_Bots) do
		if l_Bot.m_Player ~= nil and l_Bot.m_Player.teamId == p_Order.team and l_Bot.m_Player.soldier ~= nil
			and not l_Bot:IsInactive() then
			s_Live[#s_Live + 1] = l_Bot
		end
	end
	return s_Live, #s_Bots
end

---The browser clicks a 2D map, so y is 0. Find the ground (or roof) under the point.
local function _Ground(p_X, p_Y, p_Z)
	if p_Y ~= nil and p_Y ~= 0 then return Vec3(p_X, p_Y, p_Z) end
	local s_Flags = RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll | RayCastFlags.DontCheckWater
	---@cast s_Flags RayCastFlags
	local s_Hit = RaycastManager:CollisionRaycast(Vec3(p_X, 1500.0, p_Z), Vec3(p_X, -500.0, p_Z), 1, 0, s_Flags)[1]
	if s_Hit ~= nil then return s_Hit.position + Vec3(0, 0.1, 0) end
	return nil
end

local OFF_TARGET = 25.0  -- metres: past this the bot walks to the closest reachable point and stops there
local START_RANGE = 40.0 -- metres around the bot searched for a way onto the mesh
local ISLAND_REPORT = 60.0 -- metres: a bot's mesh part ending this far from the target is reported as an island

---The mesh point closest to p_Position among the points of one connected part. The mesh falls apart into
---parts (Mesh.Part[point]) and a route only exists inside one, so the geometrically closest point to a
---click is often unreachable for the bot (another part: a roof, the carrier, a fenced yard).
---p_Flat: compare on the map only (x/z). For an order clicked on the 2D map the height is a raycast from above,
---which stops on whatever is on top (a canopy, a walkway, a roof) rather than the street the click meant.
local function _ClosestInPart(p_Mesh, p_Part, p_Position, p_Parts, p_Flat)
	local s_Parts = p_Parts or p_Mesh.Part
	local s_Best, s_BestDistance = nil, math.huge
	local s_X, s_Y, s_Z = p_Position.x, p_Position.y, p_Position.z
	local s_HeightWeight = p_Flat and 0.0 or 2.0
	for l_Index, l_Point in ipairs(p_Mesh.Points) do
		if s_Parts[l_Index] == p_Part then
			local s_Distance = (l_Point.X - s_X) ^ 2 + ((l_Point.Y - s_Y) * s_HeightWeight) ^ 2 + (l_Point.Z - s_Z) ^ 2
			if s_Distance < s_BestDistance then
				s_Best, s_BestDistance = l_Index, s_Distance
			end
		end
	end
	return s_Best
end

---Way-points from the bot to p_End over the nav-mesh, the end actually reached (p_End, or the closest
---reachable mesh point to it), and a note; nil + reason when there is no route.
-- walk mesh islands already reported, per mesh and pair of parts (logged once each)
local m_IslandReports = setmetatable({}, { __mode = 'k' })

---p_Flat: p_End came from a 2D map point (see _ClosestInPart).
local function _Route(p_Bot, p_End, p_Flat)
	local s_Mesh = m_NavZones:GetMesh()
	if s_Mesh == nil or #s_Mesh.Points == 0 then return nil, 'no nav-mesh on this level' end
	-- Where the bot gets onto the mesh. The single closest point can be a little island (a few points in a
	-- yard), so look at every part with a point within START_RANGE of the bot and take the part that gets
	-- closest to the target; the bot walks the last metres to that part's nearest point.
	local s_Here = p_Bot.m_Player.soldier.worldTransform.trans
	local s_Candidates = {} -- part -> nearest point of that part to the bot
	local s_Best = {}       -- part -> distance²
	for l_Index, l_Point in ipairs(s_Mesh.Points) do
		local s_Distance = (l_Point.X - s_Here.x) ^ 2 + ((l_Point.Y - s_Here.y) * 2.0) ^ 2 + (l_Point.Z - s_Here.z) ^ 2
		if s_Distance <= START_RANGE * START_RANGE then
			local s_Part = s_Mesh.Part[l_Index]
			if s_Part ~= nil and s_Distance < (s_Best[s_Part] or math.huge) then
				s_Candidates[s_Part], s_Best[s_Part] = l_Index, s_Distance
			end
		end
	end
	if next(s_Candidates) == nil then
		local s_Closest = m_NavZones:Closest(s_Mesh, s_Here)
		if s_Closest == nil then return nil, 'the bot is not near the nav-mesh' end
		s_Candidates[s_Mesh.Part[s_Closest]] = s_Closest
	end

	local s_From, s_To, s_ToDistance = nil, nil, math.huge
	for l_Part, l_Start in pairs(s_Candidates) do
		local l_End = _ClosestInPart(s_Mesh, l_Part, p_End, nil, p_Flat)
		if l_End ~= nil then
			local l_Point = s_Mesh.Points[l_End]
			local l_Distance = (l_Point.X - p_End.x) ^ 2 + (l_Point.Z - p_End.z) ^ 2
			if l_Distance < s_ToDistance then
				s_From, s_To, s_ToDistance = l_Start, l_End, l_Distance
			end
		end
	end
	if s_To == nil then return nil, 'nothing reachable from where the bot is' end

	-- The bot's own part does not reach the target's part: the mesh has an island there, a bake defect (the
	-- mesh is baked from the layout the server loads; a gap the game does not have is fixed in the bake).
	-- Reported once per pair of parts with both ends; the bot routes as far as its own part goes. This used
	-- to walk straight over the terrain to the other part, which hid the islands.
	local s_Points = {}
	local s_BridgeNote = nil
	if math.sqrt(s_ToDistance) > ISLAND_REPORT then
		local s_TargetPoint = m_NavZones:Closest(s_Mesh, p_End)
		local s_TargetPart = s_TargetPoint ~= nil and s_Mesh.Part[s_TargetPoint] or nil
		local s_OwnPart = s_Mesh.Part[s_From]
		if s_TargetPart ~= nil and s_TargetPart ~= s_OwnPart then
			-- _Route is a plain function: this was `self.m_IslandReports`, an undefined global, so every order to a
			-- target on another mesh part raised a Lua error instead of routing the bot as far as its part goes
			local s_Seen = m_IslandReports[s_Mesh]
			if s_Seen == nil then s_Seen = {}; m_IslandReports[s_Mesh] = s_Seen end
			local s_Key = tostring(s_OwnPart) .. '>' .. tostring(s_TargetPart)
			if not s_Seen[s_Key] then
				s_Seen[s_Key] = true
				local s_Reach = s_Mesh.Points[s_To]
				m_Logger:Write(string.format('walk mesh island: a bot at (%.0f,%.0f,%.0f) in part %s (%d points) cannot reach part %s (%d points) at (%.0f,%.0f,%.0f); its part ends at (%.0f,%.0f,%.0f), %.0f m short',
					s_Here.x, s_Here.y, s_Here.z, tostring(s_OwnPart), s_Mesh.PartSize[s_OwnPart] or 0, tostring(s_TargetPart), s_Mesh.PartSize[s_TargetPart] or 0,
					p_End.x, p_End.y, p_End.z, s_Reach.X, s_Reach.Y, s_Reach.Z, math.sqrt(s_ToDistance)))
			end
			s_BridgeNote = 'the mesh part ends short of the target'
		end
	end

	local s_Route = m_NavZones:Route(s_Mesh, s_From, s_To, p_Bot.m_RouteSeed)
	if s_Route == nil then return nil, 'no route over the nav-mesh' end

	-- Every way-point remembers the mesh connection it belongs to (From-To): a bot stuck on it reports that
	-- connection (NavDynamic probes it, everybody routes around it). Corners where the mesh says to jump
	-- (a low wall, a ledge) carry the jump flag the path follower knows (ExtraMode 1).
	local s_Leg = 1
	for _, l_Point in ipairs(m_NavZones:Positions(s_Mesh, s_Route)) do
		local s_Jump = (l_Point.Flags or 0) & NavZoneFlags.Jump ~= 0
		s_Points[#s_Points + 1] = {
			SpeedMode = BotMoveSpeeds.Sprint, Position = l_Point.Position, ExtraMode = s_Jump and 1 or 0,
			EdgeFrom = s_Route[s_Leg], EdgeTo = s_Route[s_Leg + 1],
		}
		if l_Point.Point ~= nil then s_Leg = s_Leg + 1 end
	end
	local s_Last = s_Mesh.Points[s_To]
	local s_Reach = Vec3(s_Last.X, s_Last.Y, s_Last.Z)
	local s_Off = math.sqrt((s_Reach.x - p_End.x) ^ 2 + (s_Reach.z - p_End.z) ^ 2)
	if s_Off <= OFF_TARGET then
		-- the target itself is on open ground next to the mesh: finish the last metres straight
		s_Points[#s_Points + 1] = { SpeedMode = BotMoveSpeeds.Sprint, Position = p_End }
		return s_Points, p_End, s_BridgeNote
	end
	local s_Note = string.format('closest reachable point is %d m from the target', math.floor(s_Off))
	if s_BridgeNote ~= nil then s_Note = s_BridgeNote .. ', ' .. s_Note end
	return s_Points, s_Reach, s_Note
end

---Take the bot off its own movement and onto p_Points (empty = hold where it is).
local function _Command(p_Bot, p_OrderId, p_Points)
	p_Bot._TargetPoint = nil
	p_Bot._NextTargetPoint = nil
	p_Bot.m_Zone = nil
	p_Bot.m_Border = nil
	p_Bot._FollowTargetPlayer = nil -- a member following its squad leader: the order wins
	p_Bot._RemoteWalk = { CommandId = _CommandId(p_OrderId) }
	p_Bot._FollowWayPoints = p_Points
	-- A new route starts with no obstacle history: a retry count or skip left from the last walk made the
	-- movement code skip the first points of this one.
	p_Bot._ObstacleRetryCounter = 0
	p_Bot._StuckTimer = 0.0
	p_Bot._LastWayDistance = 1000.0
	if p_Bot._ResetObstacleSequence ~= nil then p_Bot:_ResetObstacleSequence() end
	Events:Dispatch('RMCommander:UnitOrder', p_Bot.m_Player.id, p_OrderId)
end

local function _Carries(p_Bot, p_OrderId)
	return p_Bot._RemoteWalk ~= nil and p_Bot._RemoteWalk.CommandId == _CommandId(p_OrderId)
end

---A route for one bot to a position, for the squad leader AI. nil + reason without one.
function CommanderExecutor:RouteBot(p_Bot, p_End)
	if p_Bot.m_Player == nil or p_Bot.m_Player.soldier == nil then return nil, 'dead' end
	local s_Ok, s_Points, s_Reach, s_Note = pcall(_Route, p_Bot, p_End)
	if not s_Ok then return nil, tostring(s_Points) end
	return s_Points, s_Reach, s_Note
end

local VEHICLE_ATTACH = 25.0   -- metres: the drivable ground must begin this close to the vehicle
local VEHICLE_HULL = 3.5     -- metres from the vehicle's origin the clear-line check starts (outside its own hull)
local VEHICLE_ATTACH_GRADE = 0.3 -- the first point may not be further up than this per metre
local ATTACH_RAYS = 6        -- clear-line checks per route at most
local VEHICLE_PROGRESS = 70.0 -- metres closer to the objective a ride must get, or it is not worth mounting

---A route for the vehicle p_Bot drives, over the vehicle mesh (the bake's drivable ground), to the drivable point
---closest to p_End inside the part the vehicle can reach: points, the point actually reached, and a note.
---nil + reason without one. The way-points start with the mesh entry point (the route's corners do not include
---it) and keep every baked corner.
function CommanderExecutor:RouteVehicle(p_Bot, p_End)
	local s_Mesh = m_NavZones:GetVehicleMesh()
	if s_Mesh == nil or #s_Mesh.Points == 0 then return nil, 'no vehicle mesh on this level' end
	local s_Player = p_Bot.m_Player
	local s_Vehicle = s_Player and s_Player.controlledControllable
	if s_Vehicle == nil or s_Vehicle == s_Player.soldier or s_Player.controlledEntryId ~= 0 then
		return nil, 'not the vehicle driver'
	end
	local s_Here = s_Vehicle.transform.trans
	-- Start at a mesh point AHEAD of the nose when there is one within reach: a parked vehicle given the
	-- closest point behind it backed along its route or oscillated between reverse and forward (measured
	-- at both XP1_001 mains). The closest point is the fallback.
	-- The straight line from the vehicle to that point must be clear: the point is not on a baked edge from where
	-- the vehicle stands, and attempt 58's US transport was sent through a security booth to the nearest point ahead.
	-- A ray 1.2 m up from VEHICLE_HULL out (past the vehicle's own hull) to the point; nearest first, at most
	-- ATTACH_RAYS of them; ahead of the nose preferred, then any direction, then the closest point as before.
	local s_From = nil
	local s_Forward = s_Vehicle.transform.forward
	local s_Candidates = m_NavZones:PointsAround(s_Mesh, s_Here, VEHICLE_ATTACH) or {}
	local s_Ahead, s_Any = {}, {}
	for _, l_Index in ipairs(s_Candidates) do
		local l_Point = s_Mesh.Points[l_Index]
		local s_Dx, s_Dz = l_Point.X - s_Here.x, l_Point.Z - s_Here.z
		local s_D = math.sqrt(s_Dx * s_Dx + s_Dz * s_Dz)
		-- and not up a slope steeper than a transport climbs (engine climb test: ~0.25-0.3 from a standstill): a
		-- transport that slid off a road (attempt 82, (-5,154,139)) was re-routed to a point 6 m up a 0.6 grade
		if s_D > VEHICLE_HULL + 0.5 and s_D <= VEHICLE_ATTACH and math.abs(l_Point.Y - s_Here.y) <= 2.5
			and (l_Point.Y - s_Here.y) / s_D <= VEHICLE_ATTACH_GRADE then
			local s_Dot = (s_Dx * s_Forward.x + s_Dz * s_Forward.z) / s_D
			local s_Entry = { Index = l_Index, D = s_D }
			if s_Dot > 0.2 then s_Ahead[#s_Ahead + 1] = s_Entry end
			s_Any[#s_Any + 1] = s_Entry
		end
	end
	local function clear(p_Entry)
		local l_Point = s_Mesh.Points[p_Entry.Index]
		local s_Dx, s_Dz = (l_Point.X - s_Here.x) / p_Entry.D, (l_Point.Z - s_Here.z) / p_Entry.D
		local s_Ok, s_Hits = pcall(function()
			return RaycastManager:CollisionRaycast(Vec3(s_Here.x + s_Dx * VEHICLE_HULL, s_Here.y + 1.2, s_Here.z + s_Dz * VEHICLE_HULL),
				Vec3(l_Point.X, l_Point.Y + 1.2, l_Point.Z), 1, 0,
				RayCastFlags.DontCheckWater | RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll)
		end)
		return s_Ok and (s_Hits == nil or #s_Hits == 0)
	end
	local s_Rays, s_Tested = 0, {}
	for _, l_List in ipairs({ s_Ahead, s_Any }) do
		table.sort(l_List, function(p_A, p_B) return p_A.D < p_B.D end)
		for _, l_Entry in ipairs(l_List) do
			if s_From ~= nil or s_Rays >= ATTACH_RAYS then break end
			if not s_Tested[l_Entry.Index] then
				s_Tested[l_Entry.Index] = true
				s_Rays = s_Rays + 1
				if clear(l_Entry) then s_From = l_Entry.Index end
			end
		end
	end
	if s_From == nil then s_From = m_NavZones:Closest(s_Mesh, s_Here, nil, VEHICLE_ATTACH) end
	if s_From == nil then return nil, string.format('no drivable ground within %d m', VEHICLE_ATTACH) end
	local s_First = s_Mesh.Points[s_From]
	if math.abs(s_First.Y - s_Here.y) > 2.5 then return nil, 'the drivable ground is on another level' end
	-- the vehicle's class: edges that pass something only some classes break (a guardrail a tank drives
	-- through, a transport does not) are open to those classes only
	local s_Class = m_NavZones:VehicleClassBit(s_Mesh, s_Vehicle)
	local s_Parts = m_NavZones:ClassParts(s_Mesh, s_Class)
	local s_To = _ClosestInPart(s_Mesh, s_Parts[s_From], p_End, s_Parts)
	if s_To == nil or s_To == s_From then return nil, 'no useful reachable vehicle route' end
	local s_Last = s_Mesh.Points[s_To]
	local s_StartDistance = math.sqrt((s_Here.x - p_End.x) ^ 2 + (s_Here.z - p_End.z) ^ 2)
	local s_EndDistance = math.sqrt((s_Last.X - p_End.x) ^ 2 + (s_Last.Z - p_End.z) ^ 2)
	if s_StartDistance - s_EndDistance < VEHICLE_PROGRESS then
		return nil, string.format('the drivable ground ends %d m from the objective, only %d m closer than here',
			math.floor(s_EndDistance), math.floor(s_StartDistance - s_EndDistance))
	end
	-- round transports other squads left stuck (SquadLeaderAI's wrecks)
	local s_Danger = g_SquadLeaderAI ~= nil and g_SquadLeaderAI.WreckDanger ~= nil and g_SquadLeaderAI:WreckDanger(s_Mesh) or nil
	local s_Route = m_NavZones:Route(s_Mesh, s_From, s_To, p_Bot.m_RouteSeed, s_Danger, s_Class)
	if s_Route == nil then return nil, 'no route over the vehicle mesh' end
	local s_Points = {}
	if (s_First.X - s_Here.x) ^ 2 + (s_First.Z - s_Here.z) ^ 2 > 9.0 then
		s_Points[1] = { SpeedMode = BotMoveSpeeds.Sprint, Position = Vec3(s_First.X, s_First.Y, s_First.Z) }
	end
	for _, l_Point in ipairs(m_NavZones:Positions(s_Mesh, s_Route)) do
		s_Points[#s_Points + 1] = { SpeedMode = BotMoveSpeeds.Sprint, Position = l_Point.Position, Narrow = l_Point.Narrow, Tight = l_Point.Tight }
	end
	return s_Points, Vec3(s_Last.X, s_Last.Y, s_Last.Z),
		string.format('%d m of driving ends %d m from the objective', math.floor(s_StartDistance - s_EndDistance), math.floor(s_EndDistance))
end

---Walk one bot along points (empty = hold), tagged so the bot's own movement stays off (RemoteWalk).
function CommanderExecutor:CommandBot(p_Bot, p_Tag, p_Points)
	p_Bot._TargetPoint = nil
	p_Bot._NextTargetPoint = nil
	p_Bot.m_Zone = nil
	p_Bot.m_Border = nil
	p_Bot._FollowTargetPlayer = nil
	p_Bot._RemoteWalk = { CommandId = 'sl:' .. tostring(p_Tag) }
	p_Bot._FollowWayPoints = p_Points
end

---Hand the bot back to its normal AI (only if it still carries p_OrderId, or any order when nil).
local function _Release(p_Bot, p_OrderId)
	if p_Bot._RemoteWalk == nil then return end
	if p_OrderId ~= nil and not _Carries(p_Bot, p_OrderId) then return end
	p_Bot._RemoteWalk = nil
	p_Bot._FollowWayPoints = {}
	local s_Soldier = p_Bot.m_Player and p_Bot.m_Player.soldier
	if s_Soldier ~= nil then
		pcall(p_Bot.TryEnterZoneAt, p_Bot, s_Soldier.worldTransform.trans)
	end
	if p_Bot.m_Player ~= nil then Events:Dispatch('RMCommander:UnitOrder', p_Bot.m_Player.id, 0) end
end

-- ─── Orders ─────────────────────────────────────────────────────────────────

---Orders arrive from the bridge's Engine:Update; they are started in the bots' own update pass, where the
---ground raycast of a route is safe (from Engine:Update the server deadlocked).
function CommanderExecutor:OnOrder(p_Order)
	self.m_Pending = self.m_Pending or {}
	self.m_Pending[#self.m_Pending + 1] = p_Order
end

function CommanderExecutor:_StartPending()
	local s_Pending = self.m_Pending
	if s_Pending == nil or #s_Pending == 0 then return end
	self.m_Pending = {}
	for _, l_Order in ipairs(s_Pending) do
		local s_Ok, s_Error = pcall(self._Start, self, l_Order)
		if not s_Ok then
			m_Logger:Error('order ' .. tostring(l_Order and l_Order.id) .. ': ' .. tostring(s_Error))
			_Status(l_Order and _Id(l_Order.id), 'failed', 'executor error: ' .. tostring(s_Error))
		end
	end
end

function CommanderExecutor:_Start(p_Order)
	local s_Id = _Id(p_Order.id)
	-- An automatic order (CommanderAI, through the database): the squad leader AI already has the objective;
	-- it reports the status under this id. Cancel and release still go through the executor below.
	if p_Order.auto and p_Order.targetKind == 'squad' and g_SquadLeaderAI ~= nil and p_Order.kind ~= 'release' then
		local s_Objective = g_SquadLeaderAI:GetObjective(p_Order.team, p_Order.targetId)
		if s_Objective == nil then
			m_Logger:Write(string.format('order %s: auto, but the squad leader AI has no objective for %s/%s',
				tostring(s_Id), tostring(p_Order.team), tostring(p_Order.targetId)))
		end
		if s_Objective ~= nil then
			s_Objective.orderId = s_Id
			g_SquadLeaderAI:SetObjective(p_Order.team, p_Order.targetId, s_Objective)
			return _Status(s_Id, 'executing', 'squad leader has it')
		end
	end
	-- a human's order: the squad leader AI lets go of that squad (a bot's squad for a single-bot order)
	if not p_Order.auto and g_SquadLeaderAI ~= nil then
		local s_Squad = p_Order.targetId
		if p_Order.targetKind == 'unit' then
			local s_Bot = m_BotManager:GetBotById(p_Order.targetId)
			s_Squad = s_Bot and s_Bot.m_Player and s_Bot.m_Player.squadId or nil
		end
		if s_Squad ~= nil then g_SquadLeaderAI:Release(p_Order.team, s_Squad) end
	end
	local s_Bots, s_Total = _BotsFor(p_Order)
	if #s_Bots == 0 then
		local s_Why = 'all of its bots are dead'
		if s_Total == 0 then
			s_Why = p_Order.targetKind == 'unit' and 'that unit is not a bot' or 'no bots in that squad'
		end
		return _Status(s_Id, 'failed', s_Why)
	end

	-- a bot carries one order: take these bots out of whatever order they had
	local s_Taken = {}
	for _, l_Bot in ipairs(s_Bots) do s_Taken[l_Bot] = true end
	for _, l_State in pairs(self.m_Orders) do
		for l_Index = #l_State.Bots, 1, -1 do
			if s_Taken[l_State.Bots[l_Index].Bot] then table.remove(l_State.Bots, l_Index) end
		end
	end

	if p_Order.kind == 'release' then
		for _, l_Bot in ipairs(s_Bots) do _Release(l_Bot, nil) end
		return _Status(s_Id, 'done', #s_Bots .. ' bots back on their own')
	end

	if p_Order.kind == 'hold' then
		for _, l_Bot in ipairs(s_Bots) do _Command(l_Bot, s_Id, {}) end
		return _Status(s_Id, 'done', #s_Bots .. ' bots holding')
	end

	if not POSITIONAL[p_Order.kind] then
		return _Status(s_Id, 'failed', 'order kind ' .. tostring(p_Order.kind) .. ' is not supported by fun-bots yet')
	end

	-- where to: regroup on the squad leader (any player, human or bot), everything else on the order point
	local s_Centre = nil
	-- A point clicked on the 2D map has no height (0): _Ground supplies one, and routing ignores it.
	local s_Flat = false
	if p_Order.kind == 'regroup' then
		for _, l_Player in ipairs(PlayerManager:GetPlayersBySquad(p_Order.team, s_Bots[1].m_Player.squadId)) do
			if l_Player.isSquadLeader and l_Player.soldier ~= nil then
				s_Centre = l_Player.soldier.worldTransform.trans:Clone()
			end
		end
		if s_Centre == nil then s_Centre = s_Bots[1].m_Player.soldier.worldTransform.trans:Clone() end
	else
		s_Flat = p_Order.y == nil or p_Order.y == 0
		s_Centre = _Ground(p_Order.x, p_Order.y, p_Order.z)
		if s_Centre == nil then return _Status(s_Id, 'failed', 'no ground at that point') end
	end

	local s_Now = m_Utilities:GetTime()
	local s_State = { Id = s_Id, Kind = p_Order.kind, Bots = {}, Started = s_Now }
	local s_Failures = {}
	local s_ShortNote = nil
	for l_Index, l_Bot in ipairs(s_Bots) do
		local s_Angle = (l_Index - 1) / #s_Bots * 2 * math.pi
		local s_End = s_Centre
		if #s_Bots > 1 then s_End = s_Centre + Vec3(math.cos(s_Angle) * SPREAD, 0, math.sin(s_Angle) * SPREAD) end
		local s_Points, s_Reach, s_Note = _Route(l_Bot, s_End, s_Flat)
		if s_Points == nil then
			s_Failures[#s_Failures + 1] = s_Reach -- the reason
		else
			_Command(l_Bot, s_Id, s_Points)
			local s_Here = l_Bot.m_Player.soldier.worldTransform.trans:Clone()
			s_State.Bots[#s_State.Bots + 1] = { Bot = l_Bot, End = s_Reach, Target = s_End, Anchor = s_Here, AnchorTime = s_Now, Reroutes = 0, Flat = s_Flat }
			s_ShortNote = s_ShortNote or s_Note
		end
	end

	if #s_State.Bots == 0 then
		return _Status(s_Id, 'failed', s_Failures[1] or 'no route')
	end
	self.m_Orders[s_Id] = s_State
	local s_Note = #s_State.Bots .. ' bots en route'
	if s_ShortNote ~= nil then s_Note = s_Note .. ' (' .. s_ShortNote .. ')' end
	if #s_Failures > 0 then s_Note = s_Note .. ', ' .. #s_Failures .. ' without a route (' .. s_Failures[1] .. ')' end
	m_Logger:Write('order ' .. tostring(s_Id) .. ' ' .. p_Order.kind .. ': ' .. s_Note)
	_Status(s_Id, 'executing', s_Note)
end

function CommanderExecutor:OnCancel(p_Id)
	p_Id = _Id(p_Id)
	-- free every bot still carrying it, including ones from a finished move that now hold
	for _, l_Bot in ipairs(m_BotManager:GetBots()) do _Release(l_Bot, p_Id) end
	self.m_Orders[p_Id] = nil
end

function CommanderExecutor:OnLevelDestroy()
	self.m_Orders = {}
end

-- ─── Progress (PluginManager notify, every bot-manager update) ─────────────

---Launcher bots against enemy vehicles, every AT_CENSUS_EVERY s: per team, how many alive bots carry a rocket or
---AT missile, how many enemy ground vehicles are crewed, the closest such pair and how many pairs are within the
---launcher range (Config.MaxShootDistanceRocket). Attempt 37 ran 88 minutes with 0 AT shots; this says whether
---the two ever meet, before anything about aiming or firing is changed.
local AT_CENSUS_EVERY = 30.0
function CommanderExecutor:_AtCensus()
	local s_Range = Config.MaxShootDistanceRocket or 150
	for _, l_Team in ipairs({ TeamId.Team1, TeamId.Team2 }) do
		local s_Launchers = {}
		for _, l_Bot in ipairs(m_BotManager:GetBots(l_Team)) do
			local s_Soldier = l_Bot.m_Player and l_Bot.m_Player.soldier
			local s_Gadget = l_Bot.m_PrimaryGadget
			if s_Soldier ~= nil and s_Gadget ~= nil and (s_Gadget.type == WeaponTypes.Rocket or s_Gadget.type == WeaponTypes.MissileLand)
				and (l_Bot.m_Player.controlledControllable == nil or l_Bot.m_Player.controlledControllable == s_Soldier) then
				s_Launchers[#s_Launchers + 1] = { Bot = l_Bot, Pos = s_Soldier.worldTransform.trans }
			end
		end
		local s_Vehicles = {}
		local s_Iterator = EntityManager:GetIterator('ServerVehicleEntity')
		local s_Entity = s_Iterator:Next()
		while s_Entity ~= nil do
			local s_C = ControllableEntity(s_Entity)
			local s_Driver = s_C:GetPlayerInEntry(0)
			if s_Driver ~= nil and s_Driver.teamId ~= l_Team then
				s_Vehicles[#s_Vehicles + 1] = { Name = tostring(m_Vehicles:GetVehicleNameOfEntity(s_C)), Pos = s_C.transform.trans }
			end
			s_Entity = s_Iterator:Next()
		end
		local s_Best, s_BestText, s_InRange = math.huge, '-', 0
		for _, l_L in ipairs(s_Launchers) do
			for _, l_V in ipairs(s_Vehicles) do
				local s_D = l_L.Pos:Distance(l_V.Pos)
				if s_D <= s_Range then s_InRange = s_InRange + 1 end
				if s_D < s_Best then
					s_Best = s_D
					s_BestText = string.format('%s (%s) %.0f m from %s at (%.0f,%.0f), shooting at %s', l_L.Bot.m_Player.name, tostring(l_L.Bot.m_PrimaryGadget.name),
						s_D, l_V.Name, l_V.Pos.x, l_V.Pos.z, tostring(l_L.Bot._ShootPlayer and l_L.Bot._ShootPlayer.name))
				end
			end
		end
		m_Logger:Write(string.format('AT census team %d: %d launcher bots on foot, %d crewed enemy vehicles, %d pairs within %d m; closest: %s',
			l_Team, #s_Launchers, #s_Vehicles, s_InRange, s_Range, s_BestText))
	end
end

function CommanderExecutor:OnBotManagerPreUpdate(p_DeltaTime)
	-- the live engine's verdict on the vehicle mesh, a few hundred rays per pass until it is done
	if not self.m_VehicleCheckFailed then
		local s_Ok, s_Error = pcall(function() return m_NavZones:VehicleCheckStep() end)
		if not s_Ok then
			self.m_VehicleCheckFailed = true
			m_Logger:Write('vehicle mesh check failed: ' .. tostring(s_Error))
		end
	end
	self:_StartPending()
	local s_Now = m_Utilities:GetTime()
	if s_Now - (self.m_AtCensusAt or 0) >= AT_CENSUS_EVERY then
		self.m_AtCensusAt = s_Now
		pcall(function() self:_AtCensus() end)
	end
	if s_Now < self.m_NextUpdate then return end
	self.m_NextUpdate = s_Now + UPDATE_INTERVAL

	for l_Id, l_State in pairs(self.m_Orders) do
		local s_Walking, s_Arrived, s_Lost, s_Stuck = 0, 0, 0, 0
		for _, l_Entry in ipairs(l_State.Bots) do
			local s_Bot = l_Entry.Bot
			local s_Soldier = s_Bot.m_Player and s_Bot.m_Player.soldier
			if l_Entry.Lost then
				s_Lost = s_Lost + 1
			elseif l_Entry.Stuck then
				s_Stuck = s_Stuck + 1
			elseif s_Soldier == nil or not _Carries(s_Bot, l_Id) then
				l_Entry.Lost = true -- died (a respawn clears _RemoteWalk) or taken by another order
				s_Lost = s_Lost + 1
				m_Logger:Write(string.format('order %s: lost %s (soldier=%s remoteWalk=%s)', tostring(l_Id),
					tostring(s_Bot.m_Player and s_Bot.m_Player.name), tostring(s_Soldier ~= nil),
					tostring(s_Bot._RemoteWalk and s_Bot._RemoteWalk.CommandId)))
			elseif l_Entry.Arrived then
				s_Arrived = s_Arrived + 1
			else
				local s_Here = s_Soldier.worldTransform.trans
				-- Arrived = at the end point. An empty way-point list alone is not arrival: the movement code's
				-- obstacle handling skips way-points it cannot reach, and used up a whole route this way while the
				-- bot stood 14-20 m short (vu-devenv mac-test-20261216-070132/-070157 reported "1/1 arrived").
				-- On the map (x/z), like the 2D click the order came from: the end's height is a ground raycast from
				-- above, which can hit a roof or canopy metres over where the bot stands (-072743: 0.3 m away on the
				-- map, never "arrived" in 3D).
				local s_UsedUp = #s_Bot._FollowWayPoints == 0
				local s_MapDistance = math.sqrt((s_Here.x - l_Entry.End.x) ^ 2 + (s_Here.z - l_Entry.End.z) ^ 2)
				if s_MapDistance <= END_RANGE then
					l_Entry.Arrived = true
					s_Bot._FollowWayPoints = {} -- hold the spot
					s_Arrived = s_Arrived + 1
				elseif not s_UsedUp and s_Here:Distance(l_Entry.Anchor) >= 1.0 then
					l_Entry.Anchor, l_Entry.AnchorTime = s_Here:Clone(), s_Now
					s_Walking = s_Walking + 1
				elseif s_UsedUp or s_Now - l_Entry.AnchorTime > STUCK_TIME then
					-- No progress on this connection: give it up for everyone (penalty, removed once NavDynamic's
					-- raycast finds geometry in the way), and route the bot around it. After MAX_REROUTES it
					-- holds where it got to, and says so.
					local s_Next = s_Bot._FollowWayPoints[1]
					if s_Next ~= nil and s_Next.EdgeFrom ~= nil and s_Next.EdgeTo ~= nil then
						local s_Mesh = m_NavZones:GetMesh()
						if s_Mesh ~= nil then
							m_NavZones:BlockEdge(s_Mesh, s_Next.EdgeFrom, s_Next.EdgeTo)
							if g_NavDynamic ~= nil then g_NavDynamic:ReportStuck(s_Next.EdgeFrom, s_Next.EdgeTo) end
						end
					end
					l_Entry.Reroutes = (l_Entry.Reroutes or 0) + 1
					local s_Points = nil
					if l_Entry.Reroutes <= MAX_REROUTES then
						s_Points = _Route(s_Bot, l_Entry.Target or l_Entry.End, l_Entry.Flat)
					end
					if s_Points ~= nil then
						_Command(s_Bot, l_Id, s_Points)
						l_Entry.Anchor, l_Entry.AnchorTime = s_Here:Clone(), s_Now
						s_Walking = s_Walking + 1
						m_Logger:Write(string.format('order %s: %s stuck, rerouted (%d)', tostring(l_Id),
							tostring(s_Bot.m_Player and s_Bot.m_Player.name), l_Entry.Reroutes))
					else
						l_Entry.Stuck = true
						s_Bot._FollowWayPoints = {}
						s_Stuck = s_Stuck + 1
					end
				else
					s_Walking = s_Walking + 1
				end
			end
		end

		local s_Total = #l_State.Bots
		if s_Total == 0 or s_Lost == s_Total then
			_Status(l_Id, 'failed', 'all bots died or were given other orders')
			self.m_Orders[l_Id] = nil
		elseif s_Walking == 0 then
			local s_Note = s_Arrived .. '/' .. s_Total .. ' arrived, holding'
			if s_Stuck > 0 then s_Note = s_Note .. ', ' .. s_Stuck .. ' stuck on the way' end
			if s_Lost > 0 then s_Note = s_Note .. ', ' .. s_Lost .. ' lost' end
			-- nobody got there: that is a failure, not "done"
			_Status(l_Id, s_Arrived > 0 and 'done' or 'failed', s_Note)
			self.m_Orders[l_Id] = nil -- the bots keep holding (their _RemoteWalk stays) until released
		elseif s_Now - l_State.Started > ORDER_TIMEOUT then
			_Status(l_Id, s_Arrived > 0 and 'done' or 'failed',
				'timed out: ' .. s_Arrived .. '/' .. s_Total .. ' arrived, ' .. s_Stuck .. ' stuck')
			self.m_Orders[l_Id] = nil
		end
	end
end

if g_CommanderExecutor == nil then
	---@type CommanderExecutor
	g_CommanderExecutor = CommanderExecutor()
end

return g_CommanderExecutor
