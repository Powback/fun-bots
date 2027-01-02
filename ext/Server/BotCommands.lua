---@class BotCommands
---@overload fun():BotCommands
BotCommands = class('BotCommands')

-- Commands from outside the bots' own AI: move a squad or a single bot somewhere, hold, let go again.
-- Another VU mod (it has its own Lua state) drives them over events (PluginManager lists the whole cross-mod
-- API); code inside fun-bots can call RouteBot / RouteVehicle / CommandBot directly.
--
--   in   Events:Dispatch('FunBots:Command', command)
--          command = { id, team, targetKind = 'squad'|'unit', targetId = squadId|playerId,
--                      kind = 'move'|'attack'|'defend'|'regroup'|'hold'|'release'|'follow', x, y, z,
--                      leader, direct, quiet }
--          id: a number (or a string) the sender picks; y = 0 (or nil): a point clicked on a 2D map
--          follow: the bots follow the player `leader` (a player id, human or bot) on its trail, as fun-bots' own
--                  "follow me" does; 'release', 'hold', a cancel or a newer command ends it
--          direct = true: no nav-mesh route, the bots go straight to the point (a few metres, open ground: a
--                  formation slot next to a leader); stuck, they are routed over the mesh after all
--          quiet = true: no log line for the command (a sender that re-issues many small ones)
--          near = metres (1 to 3, default 3): how close to the point the bot has arrived
--          manoeuvre = true: the bot keeps moving and fires on the move instead of stopping to fight
--          pinned = true: with manoeuvre, it moves on even while pinned by suppression (a move to cover)
--          cover = { x, y, z }: an enemy's position. The bot goes to the cover from there nearest to the target
--                  point instead of the point itself (NavZones' cover masks, COVER_SEARCH m around it, a spot no
--                  other bot was sent to), and crouches into low cover. Without cover there: the point itself.
--          kind 'fire': no movement, the bot keeps the command it has. It fires at the player `at` (a player id) for
--                  `seconds`, seen or not (covering fire). 'done', or 'failed' when it cannot.
--          kinds 'enter', 'exit', 'drive': vehicles (VehicleCommands.lua).
--        Events:Dispatch('FunBots:CommandCancel', id)
--   out  Events:Dispatch('FunBots:CommandStatus', id, 'executing'|'done'|'failed', note)
--        Events:Dispatch('FunBots:BotCommand', playerId, id)   -- id 0 when the bot is free again
--
-- How a bot is moved: the same remote walk the debug bot-walker uses. A route over the nav-mesh
-- (NavZones A*) to the point goes into _FollowWayPoints and _RemoteWalk marks the bot as remote-
-- controlled, which takes it off its path/objective movement and out of the GameDirector's stuck
-- handling. It keeps shooting on the way. Arrived, the empty way-point list makes it hold the spot
-- until the next command, a cancel or 'release' hands it back to its normal AI. A respawn clears
-- _RemoteWalk (ResetSpawnVars), so a dead bot simply drops out of its command.

---@type Logger
local m_Logger = Logger('BotCommands', true)
---@type BotManager
local m_BotManager = require('BotManager')
---@type JamFlow
local m_JamFlow = require('JamFlow')
local m_Vehicles = require('Vehicles')
---@type NavZones
local m_NavZones = require('NavZones')
---@type NavRoutes
local m_NavRoutes = require('NavRoutes')
---@type Utilities
local m_Utilities = require('__shared/Utilities')
---@type PluginManager
local m_PluginManager = require('PluginManager')
---@type VehicleCommands
local m_VehicleCommands = require('VehicleCommands')

local UPDATE_INTERVAL = 0.25  -- seconds between progress checks
local END_RANGE = 3.0         -- metres: a bot this close to its end point has arrived
local SPREAD = 4.0            -- metres between bots around the target point
local STUCK_TIME = 8.0        -- seconds without 1 m of progress: the connection is given up and the bot rerouted
local MAX_REROUTES = 3        -- times a bot is routed around a blocked connection before it holds where it got to
local COMMAND_TIMEOUT = 240.0 -- seconds before a command is reported with whatever arrived

local CROWD_WAITS = 5         -- times STUCK_TIME a bot waits behind teammates before its connection counts as blocked
local CROWD_RANGE = 1.5       -- metres: a teammate this close in the bot's direction is in its way

local COVER_SEARCH = 16.0     -- metres around the target of a `cover` command searched for a cover point
local COVER_HOLD = 20.0       -- seconds a cover point stays with the bot sent to it
local FIRE_MAX = 15.0         -- seconds of covering fire at most

local POSITIONAL = { move = true, attack = true, defend = true, regroup = true }

function BotCommands:__init()
	---@type table<integer|string, table> command id -> command state
	self.m_Commands = {}
	self.m_NextUpdate = 0.0
	self.m_CoverTaken = {} -- mesh point -> { Bot = player id, Until = time }
	self.m_Fire = {}       -- player id -> { Bot, Target, Until }: covering fire

	Events:Subscribe('FunBots:Command', self, self.OnCommand)
	Events:Subscribe('FunBots:CommandCancel', self, self.OnCancel)
	Events:Subscribe('Level:Destroy', self, self.OnLevelDestroy)

	-- an in-process plugin of its own: OnBotManagerPreUpdate runs in the bots' update pass
	m_PluginManager:Register('bot-commands', self)
end

-- ─── Helpers ────────────────────────────────────────────────────────────────

---Command ids cross the mod boundary as numbers that may arrive as floats (15.0): as a table key Lua turns
---15.0 into 15, in a string it stays "15.0". Normalise once, everywhere, or a bot tagged "cmd15.0" never
---matches its own command 15 again. A string id stays as it is.
local function _Id(p_Id)
	local s_Number = tonumber(p_Id)
	if s_Number == nil then
		if type(p_Id) == 'string' and p_Id ~= '' then return p_Id end
		return nil
	end
	return math.tointeger(s_Number) or math.floor(s_Number)
end

local function _Status(p_Id, p_Status, p_Note)
	Events:Dispatch('FunBots:CommandStatus', p_Id, p_Status, p_Note or '')
end

---The tag a bot carries while it runs a command (_RemoteWalk.CommandId; the debug rows show it).
local function _CommandId(p_CommandId)
	local s_Id = _Id(p_CommandId)
	if type(s_Id) == 'string' then return 'cmd' .. s_Id end
	return 'cmd' .. string.format('%d', s_Id or 0)
end

---Live bots a command is for, and how many bots it named before filtering out the dead.
---@return Bot[], integer
local function _BotsFor(p_Command)
	local s_Bots = {}
	if p_Command.targetKind == 'unit' then
		local s_Bot = m_BotManager:GetBotById(p_Command.targetId)
		if s_Bot ~= nil then s_Bots[1] = s_Bot end
	else
		for _, l_Bot in ipairs(m_BotManager:GetBots(p_Command.team)) do
			if l_Bot.m_Player ~= nil and l_Bot.m_Player.squadId == p_Command.targetId then
				s_Bots[#s_Bots + 1] = l_Bot
			end
		end
	end
	local s_Live = {}
	for _, l_Bot in ipairs(s_Bots) do
		if l_Bot.m_Player ~= nil and l_Bot.m_Player.teamId == p_Command.team and l_Bot.m_Player.soldier ~= nil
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

-- A jam: soldiers who stand in a narrow place (a corridor, a doorway, a staircase) make it longer for everybody who is
-- not in it yet, so the next squads take another way instead of queueing up behind them. Each one standing there adds
-- JAM_COST metres to the points up to JAM_RANGE around him, from JAM_SOLDIERS on. Measured on XP1_001: thirty bots of
-- both teams stood in one corridor 2.5 m wide for five minutes and the squads behind them kept walking in.
local JAM_CLEARANCE = 2.0  -- metres from the point to the next wall: wider ground is passed by
local JAM_RANGE = 4.0
local JAM_SOLDIERS = 3
local JAM_COST = 5.0
local JAM_SPEED = 0.7      -- m/s: slower than this he stands
local JAM_INTERVAL = 2.0   -- seconds one count is used
local FLOW_CHECK = 1.0     -- seconds between two looks for bots that stand in a one-way passage
local JAM_WAITS = 2        -- times STUCK_TIME a bot waits in a jam before it looks (once) for a way round
local m_Jams = { Mesh = nil, Time = -math.huge, Costs = {} }

---Metres per point of the walk mesh that a jam adds (JAM_*). Soldiers of both teams count.
local function _Jams(p_Mesh)
	local s_Now = m_Utilities:GetTime()
	if m_Jams.Mesh == p_Mesh and s_Now >= m_Jams.Time and s_Now - m_Jams.Time < JAM_INTERVAL then return m_Jams.Costs end
	local s_Counts = {}
	for _, l_Player in pairs(PlayerManager:GetPlayers()) do
		local s_Soldier = l_Player.soldier
		if s_Soldier ~= nil and l_Player.attachedControllable == nil then
			local s_Velocity = PhysicsEntity(s_Soldier).velocity
			if s_Velocity.x * s_Velocity.x + s_Velocity.z * s_Velocity.z < JAM_SPEED * JAM_SPEED then
				local s_Pos = s_Soldier.worldTransform.trans
				for _, l_Index in ipairs(m_NavZones:PointsAround(p_Mesh, s_Pos, JAM_RANGE)) do
					local l_Point = p_Mesh.Points[l_Index]
					if l_Point.Clearance < JAM_CLEARANCE and math.abs(l_Point.Y - s_Pos.y) < 1.5
						and (l_Point.X - s_Pos.x) ^ 2 + (l_Point.Z - s_Pos.z) ^ 2 <= JAM_RANGE * JAM_RANGE then
						s_Counts[l_Index] = (s_Counts[l_Index] or 0) + 1
					end
				end
			end
		end
	end
	local s_Costs = {}
	for l_Index, l_Count in pairs(s_Counts) do
		if l_Count >= JAM_SOLDIERS then s_Costs[l_Index] = l_Count * JAM_COST end
	end
	m_Jams = { Mesh = p_Mesh, Time = s_Now, Costs = s_Costs }
	return s_Costs
end

---What the bot's way costs more per point: jams, and where its team was killed lately (NavRoutes:Danger, as on the
---bots' own ways: some lives ignore it).
local function _WayCosts(p_Bot, p_Mesh)
	local s_Jams = _Jams(p_Mesh)
	local s_Danger = m_NavRoutes:Danger(p_Bot.m_RouteSeed, p_Bot.m_Player.teamId)
	if s_Danger == nil then return s_Jams end
	if next(s_Jams) == nil then return s_Danger end
	local s_Costs = {}
	for l_Index, l_Metres in pairs(s_Danger) do s_Costs[l_Index] = l_Metres end
	for l_Index, l_Metres in pairs(s_Jams) do s_Costs[l_Index] = (s_Costs[l_Index] or 0.0) + l_Metres end
	return s_Costs
end

local ON_WAY = 0.75      -- metres from the line between two way-points: the bot is already on that part of its way (a wall
                         -- between the two keeps him farther off)...
local ON_WAY_HIGH = 1.0  -- ...at this height difference...
local ON_WAY_AHEAD = 15.0 -- ...and at most so many metres into it

---How many way-points at the start of a route lie behind the bot. The mesh point closest to it can be behind it, or a
---cover point whose only way out leads back: on a gangway two bots turned round into the squads behind them for that,
---and thirty stood there for five minutes.
local function _Passed(p_Here, p_Start, p_Points)
	local s_From, s_Length, s_Passed = p_Start, 0.0, 0
	for l_Index, l_Point in ipairs(p_Points) do
		local s_To = l_Point.Position
		local s_X, s_Z = s_To.x - s_From.x, s_To.z - s_From.z
		local s_Leg = math.sqrt(s_X * s_X + s_Z * s_Z)
		if s_Leg > 0.05 then
			local s_Along = ((p_Here.x - s_From.x) * s_X + (p_Here.z - s_From.z) * s_Z) / s_Leg
			local s_Off = math.abs((p_Here.x - s_From.x) * s_Z - (p_Here.z - s_From.z) * s_X) / s_Leg
			local s_Y = s_From.y + (s_To.y - s_From.y) * s_Along / s_Leg
			if s_Along > 0.0 and s_Along <= s_Leg and s_Off <= ON_WAY and math.abs(p_Here.y - s_Y) <= ON_WAY_HIGH then s_Passed = l_Index - 1 end
		end
		s_Length = s_Length + s_Leg
		if s_Length > ON_WAY_AHEAD then break end
		s_From = s_To
	end
	return s_Passed
end

---p_Flat: p_End came from a 2D map point (see _ClosestInPart).
local function _Route(p_Bot, p_End, p_Flat)
	local s_Mesh = m_NavRoutes:WalkMesh()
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

	local s_Route = m_NavZones:Route(s_Mesh, s_From, s_To, p_Bot.m_RouteSeed, _WayCosts(p_Bot, s_Mesh), nil,
		m_JamFlow:Costs(s_Mesh, m_Utilities:GetTime()))
	if s_Route == nil then return nil, 'no route over the nav-mesh' end

	-- Every way-point remembers the mesh connection it belongs to (From-To): a bot stuck on it reports that
	-- connection (NavDynamic probes it, everybody routes around it). Corners where the mesh says to jump
	-- (a low wall, a ledge) carry the jump flag the path follower knows (ExtraMode 1).
	local s_Leg = 1
	for _, l_Point in ipairs(m_NavZones:Positions(s_Mesh, s_Route)) do
		local s_Flags = l_Point.Flags or 0
		local s_Jump = s_Flags & NavZoneFlags.Jump ~= 0
		local s_Node = l_Point.Point and s_Mesh.Points[l_Point.Point]
		s_Points[#s_Points + 1] = {
			SpeedMode = (s_Flags & NavZoneFlags.Crouch ~= 0) and BotMoveSpeeds.SlowCrouch or BotMoveSpeeds.Sprint,
			Position = l_Point.Position, ExtraMode = s_Jump and 1 or 0, Flags = s_Flags,
			Narrow = l_Point.Narrow, Tight = l_Point.Tight, Clearance = s_Node and s_Node.Clearance,
			EdgeFrom = s_Route[s_Leg], EdgeTo = s_Route[s_Leg + 1],
		}
		if l_Point.Point ~= nil then s_Leg = s_Leg + 1 end
	end
	local s_Start = s_Mesh.Points[s_From]
	for _ = 1, _Passed(s_Here, Vec3(s_Start.X, s_Start.Y, s_Start.Z), s_Points) do table.remove(s_Points, 1) end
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
---@param p_Options? { Manoeuvre: boolean?, MovePinned: boolean? } as CommandBot's
local function _Command(p_Bot, p_CommandId, p_Points, p_Options)
	p_Bot._TargetPoint = nil
	p_Bot._NextTargetPoint = nil
	p_Bot.m_Zone = nil
	p_Bot.m_Border = nil
	p_Bot._FollowTargetPlayer = nil -- a member following its squad leader: the command wins
	p_Bot._CommandFollow = nil
	p_Bot._RemoteWalk = { CommandId = _CommandId(p_CommandId), ManagedRoute = true,
		Manoeuvre = p_Options and p_Options.Manoeuvre or nil, MovePinned = p_Options and p_Options.MovePinned or nil }
	p_Bot._FollowWayPoints = p_Points
	-- A new route starts with no obstacle history: a retry count or skip left from the last walk made the
	-- movement code skip the first points of this one.
	p_Bot._ObstacleRetryCounter = 0
	p_Bot._StuckTimer = 0.0
	p_Bot._LastWayDistance = 1000.0
	if p_Bot._ResetObstacleSequence ~= nil then p_Bot:_ResetObstacleSequence() end
	Events:Dispatch('FunBots:BotCommand', p_Bot.m_Player.id, p_CommandId)
end

local function _Carries(p_Bot, p_CommandId)
	return p_Bot._RemoteWalk ~= nil and p_Bot._RemoteWalk.CommandId == _CommandId(p_CommandId)
end

---A route for one bot to a position (way-points for CommandBot), the end it reaches and a note. nil + reason without one.
function BotCommands:RouteBot(p_Bot, p_End)
	if p_Bot.m_Player == nil or p_Bot.m_Player.soldier == nil then return nil, 'dead' end
	local s_Ok, s_Points, s_Reach, s_Note = pcall(_Route, p_Bot, p_End)
	if not s_Ok then return nil, tostring(s_Points) end
	return s_Points, s_Reach, s_Note
end

---Cover from p_Enemy near p_Near: the mesh points within COVER_SEARCH, scored by the bake's directional masks (high
---cover best, low cover next, the old count only as a tiebreak), then by distance. Not beyond the enemy, not farther
---from it than p_Near plus a little, not a spot another bot was sent to. No raycast: the masks are verified per level.
---@return Vec3|nil position, boolean low the soldier has to crouch behind it
function BotCommands:_CoverNear(p_PlayerId, p_Near, p_Enemy, p_Now)
	local s_Mesh = m_NavZones:GetMesh()
	if s_Mesh == nil or s_Mesh.Grid == nil then return nil, false end
	local function flat(p_X, p_Z, p_B) return math.sqrt((p_X - p_B.x) ^ 2 + (p_Z - p_B.z) ^ 2) end
	local s_Best, s_BestScore, s_BestLow = nil, -math.huge, false
	for _, l_Index in ipairs(m_NavZones:PointsAround(s_Mesh, p_Near, COVER_SEARCH)) do
		local s_Point = s_Mesh.Points[l_Index]
		local s_Taken = self.m_CoverTaken[l_Index]
		local s_Free = s_Taken == nil or s_Taken.Bot == p_PlayerId or s_Taken.Until < p_Now
		local s_Masked = (s_Point.CoverLow or 0) | (s_Point.CoverHigh or 0)
		if s_Free and (s_Masked ~= 0 or (s_Point.Cover or 0) > 0) and math.abs(s_Point.Y - p_Near.y) < 3.0 then
			local s_D = flat(s_Point.X, s_Point.Z, p_Near)
			local s_ToEnemy = flat(s_Point.X, s_Point.Z, p_Enemy)
			if s_D <= COVER_SEARCH and s_ToEnemy > 6.0 and s_ToEnemy <= flat(p_Near.x, p_Near.z, p_Enemy) + 6.0 then
				local s_High = m_NavZones:CoveredFrom(s_Point, p_Enemy, true)
				local s_Low = not s_High and m_NavZones:CoveredFrom(s_Point, p_Enemy, false)
				local s_Score = (s_High and 40 or (s_Low and 25 or 0)) + (s_Point.Cover or 0) - s_D * 1.5
				if s_Masked ~= 0 and not s_High and not s_Low then s_Score = s_Score - 30 end -- its walls face the wrong way
				if s_Score > s_BestScore then s_Best, s_BestScore, s_BestLow = l_Index, s_Score, s_Low end
			end
		end
	end
	if s_Best == nil then return nil, false end
	self.m_CoverTaken[s_Best] = { Bot = p_PlayerId, Until = p_Now + COVER_HOLD }
	local s_Point = s_Mesh.Points[s_Best]
	return Vec3(s_Point.X, s_Point.Y, s_Point.Z), s_BestLow
end

---Covering fire (kind 'fire'): the bot shoots at a player for a few seconds, its movement command stays as it is.
function BotCommands:_StartFire(p_Command, p_Bots, p_Now)
	local s_Target = PlayerManager:GetPlayerById(math.tointeger(tonumber(p_Command.at) or -1) or -1)
	if s_Target == nil or s_Target.soldier == nil then return _Status(_Id(p_Command.id), 'failed', 'nobody alive to fire at') end
	local s_Count, s_Why = 0, ''
	local s_InVehicle = m_Vehicles:FindOutVehicleType(s_Target) ~= VehicleTypes.NoVehicle
	for _, l_Bot in ipairs(p_Bots) do
		-- a launcher told to fire at a vehicle lets go of the soldier it shoots at: it kept to him for its whole minute
		-- in range of an IFV, thirteen orders to fire at that came to nothing
		if s_InVehicle and l_Bot._ShootPlayer ~= nil and l_Bot._ShootPlayer ~= s_Target then l_Bot:AbortAttack() end
		if l_Bot:ShootAt(s_Target, true, true) then
			self.m_Fire[l_Bot.m_Player.id] = { Bot = l_Bot, Target = s_Target,
				Until = p_Now + math.min(FIRE_MAX, math.max(1.0, tonumber(p_Command.seconds) or 5.0)) }
			s_Count = s_Count + 1
		elseif s_InVehicle then
			s_Why = string.format(' (%.0f m, launcher %s, ready again in %.0f s, action %s)', l_Bot._DistanceToPlayer or -1.0,
				tostring(l_Bot.m_PrimaryGadget ~= nil and l_Bot.m_PrimaryGadget.name), math.max(0.0, l_Bot._RocketCooldownTimer or 0.0), tostring(l_Bot._ActiveAction))
		end
	end
	return _Status(_Id(p_Command.id), s_Count > 0 and 'done' or 'failed', s_Count .. ' bots firing' .. s_Why)
end

---Does a teammate on foot stand right in front of the bot on its way to p_Next? On XP1_001 21 bots of three squads jammed
---in a corridor one soldier wide: each took the jam for a blocked connection, was routed back the other way into those
---behind it, and nobody got out for the rest of the round.
local function _MateAhead(p_Bot, p_Here, p_Next)
	local s_X, s_Z = p_Next.x - p_Here.x, p_Next.z - p_Here.z
	local s_Way = math.sqrt(s_X * s_X + s_Z * s_Z)
	if s_Way < 0.01 then return false end
	for _, l_Player in pairs(PlayerManager:GetPlayersByTeam(p_Bot.m_Player.teamId)) do
		if l_Player ~= p_Bot.m_Player and l_Player.soldier ~= nil then
			local s_Pos = l_Player.soldier.worldTransform.trans
			local s_Dx, s_Dz = s_Pos.x - p_Here.x, s_Pos.z - p_Here.z
			local s_D = math.sqrt(s_Dx * s_Dx + s_Dz * s_Dz)
			if s_D <= CROWD_RANGE and math.abs(s_Pos.y - p_Here.y) < 1.5 and s_Dx * s_X + s_Dz * s_Z > 0.3 * s_D * s_Way then return true end
		end
	end
	return false
end

local VEHICLE_ATTACH = 25.0   -- metres: the drivable ground must begin this close to the vehicle
local VEHICLE_CLOSED = 1000.0 -- route cost of a mesh point (VehicleCommands' CLOSED_COST) from which on no route starts there
local VEHICLE_HULL = 3.5     -- metres from the vehicle's origin the clear-line check starts (outside its own hull)
local VEHICLE_ATTACH_GRADE = 0.3 -- the first point may not be further up than this per metre
local ATTACH_RAYS = 6        -- clear-line checks per route at most
local VEHICLE_PROGRESS = 70.0 -- metres closer to the objective a ride must get, or it is not worth mounting

local PARK_RANGE = 30.0        -- metres round the end of the drivable ground a vehicle that stays there looks for a place
local PARK_ROOM = 6.0          -- metres to the next wall: others get past
local PARK_WEIGHT = 5.0        -- metres of walking one metre of missing room is worth
local PARK_TAKEN = 9.0         -- metres: another vehicle this near stands there already

---Where a vehicle that is left behind stands: near the closest point, but not in a passage others need and not where
---one stands already.
local function _ParkingPlace(p_Mesh, p_Closest, p_End, p_Parts, p_Standing)
	local s_Closest = p_Mesh.Points[p_Closest]
	local s_Best, s_BestScore = p_Closest, math.huge
	for _, l_Index in ipairs(m_NavZones:PointsAround(p_Mesh, Vec3(s_Closest.X, s_Closest.Y, s_Closest.Z), PARK_RANGE) or {}) do
		local s_Point = p_Mesh.Points[l_Index]
		if p_Parts[l_Index] == p_Parts[p_Closest] and math.abs(s_Point.Y - s_Closest.Y) < 5.0 then
			local s_Score = math.sqrt((s_Point.X - p_End.x) ^ 2 + (s_Point.Z - p_End.z) ^ 2)
				+ PARK_WEIGHT * math.max(0.0, PARK_ROOM - (s_Point.Clearance or PARK_ROOM))
			for _, l_Pos in ipairs(p_Standing or {}) do
				if (s_Point.X - l_Pos.x) ^ 2 + (s_Point.Z - l_Pos.z) ^ 2 < PARK_TAKEN ^ 2 then s_Score = s_Score + PARK_RANGE break end
			end
			if s_Score < s_BestScore then s_Best, s_BestScore = l_Index, s_Score end
		end
	end
	return s_Best
end


---A route for the vehicle p_Bot drives, over the vehicle mesh (the bake's drivable ground), to the drivable point
---closest to p_End inside the part the vehicle can reach: points, the point actually reached, and a note.
---nil + reason without one. The way-points start with the mesh entry point (the route's corners do not include
---it) and keep every baked corner.
---p_Park: the vehicle is left there, so it ends where others can pass.
function BotCommands:RouteVehicle(p_Bot, p_End, p_Park)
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
	-- Plugin hook: extra costs per mesh point (e.g. round vehicles left stuck on a road), nil for none.
	-- Hook receives (vehicleMesh) and returns a point index -> cost table.
	local s_Danger = m_PluginManager:CallHook('BotCommands:VehicleRouteDanger', s_Mesh) or m_VehicleCommands:WreckDanger(s_Mesh, s_Vehicle)
	local s_Candidates = m_NavZones:PointsAround(s_Mesh, s_Here, VEHICLE_ATTACH) or {}
	-- not from the far side of the barrier it is stuck at: a low one does not stop the ray below
	local s_Open = {}
	for _, l_Index in ipairs(s_Candidates) do
		if s_Danger == nil or (s_Danger[l_Index] or 0) < VEHICLE_CLOSED then s_Open[#s_Open + 1] = l_Index end
	end
	local s_Fewer = #s_Open > 0 and #s_Open < #s_Candidates
	if s_Fewer then s_Candidates = s_Open end
	local s_Ahead, s_Any = {}, {}
	for _, l_Index in ipairs(s_Candidates) do
		local l_Point = s_Mesh.Points[l_Index]
		local s_Dx, s_Dz = l_Point.X - s_Here.x, l_Point.Z - s_Here.z
		local s_D = math.sqrt(s_Dx * s_Dx + s_Dz * s_Dz)
		-- not a scrap of ground with a guessed gap as its only way: a Humvee in its shed was sent to one behind the
		-- wall beside it, five rounds out of five
		local s_Ways = s_Mesh.Neighbours ~= nil and s_Mesh.Neighbours[l_Index] or {}
		local s_Joined = #s_Ways ~= 1 or not s_Ways[1].Unsure
		-- and not up a slope steeper than a transport climbs (engine climb test: ~0.25-0.3 from a standstill): a
		-- transport that slid off a road (attempt 82, (-5,154,139)) was re-routed to a point 6 m up a 0.6 grade
		if s_Joined and s_D > VEHICLE_HULL + 0.5 and s_D <= VEHICLE_ATTACH and math.abs(l_Point.Y - s_Here.y) <= 2.5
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
	if s_From == nil and s_Fewer and s_Any[1] ~= nil then s_From = s_Any[1].Index end
	if s_From == nil then s_From = m_NavZones:Closest(s_Mesh, s_Here, nil, VEHICLE_ATTACH) end
	if s_From == nil then return nil, string.format('no drivable ground within %d m', VEHICLE_ATTACH) end
	local s_First = s_Mesh.Points[s_From]
	if math.abs(s_First.Y - s_Here.y) > 2.5 then return nil, 'the drivable ground is on another level' end
	-- the vehicle's class: edges that pass something only some classes break (a guardrail a tank drives
	-- through, a transport does not) are open to those classes only
	local s_Class = m_NavZones:VehicleClassBit(s_Mesh, s_Vehicle)
	local s_Costs = m_VehicleCommands:TankRoads(s_Mesh, s_Vehicle)
	local s_StartDistance = math.sqrt((s_Here.x - p_End.x) ^ 2 + (s_Here.z - p_End.z) ^ 2)
	local s_To, s_Last, s_EndDistance, s_Route = nil, nil, 0.0, nil
	-- the part first; when a one-way connection keeps it from there, what it really gets to
	for _, l_Part in ipairs({ 'part', 'reach' }) do
		local s_Parts = l_Part == 'part' and m_NavZones:ClassParts(s_Mesh, s_Class) or m_NavZones:Reach(s_Mesh, s_From, s_Class)
		s_To = _ClosestInPart(s_Mesh, s_Parts[s_From], p_End, s_Parts)
		if s_To == nil or s_To == s_From then return nil, 'no useful reachable vehicle route' end
		if p_Park then s_To = _ParkingPlace(s_Mesh, s_To, p_End, s_Parts, m_VehicleCommands:Standing(s_Vehicle)) end
		s_Last = s_Mesh.Points[s_To]
		s_EndDistance = math.sqrt((s_Last.X - p_End.x) ^ 2 + (s_Last.Z - p_End.z) ^ 2)
		if s_StartDistance - s_EndDistance < VEHICLE_PROGRESS then
			return nil, string.format('the drivable ground ends %d m from the objective, only %d m closer than here',
				math.floor(s_EndDistance), math.floor(s_StartDistance - s_EndDistance))
		end
		s_Route = m_NavZones:Route(s_Mesh, s_From, s_To, p_Bot.m_RouteSeed, s_Danger, s_Class, s_Costs)
		if s_Route ~= nil then break end
	end
	if s_Route == nil then return nil, 'no route over the vehicle mesh' end
	local s_Points = {}
	if (s_First.X - s_Here.x) ^ 2 + (s_First.Z - s_Here.z) ^ 2 > 9.0 then
		s_Points[1] = { SpeedMode = BotMoveSpeeds.Sprint, Position = Vec3(s_First.X, s_First.Y, s_First.Z) }
	end
	for _, l_Point in ipairs(m_NavZones:Positions(s_Mesh, s_Route, s_Class)) do
		s_Points[#s_Points + 1] = { SpeedMode = BotMoveSpeeds.Sprint, Position = l_Point.Position, Narrow = l_Point.Narrow, Tight = l_Point.Tight, Clearance = l_Point.Clearance }
	end
	return s_Points, Vec3(s_Last.X, s_Last.Y, s_Last.Z),
		string.format('%d m of driving ends %d m from the objective', math.floor(s_StartDistance - s_EndDistance), math.floor(s_EndDistance))
end

---Walk one bot along points (empty = hold), tagged so the bot's own movement stays off (RemoteWalk).
---p_Options (optional): Manoeuvre = true: the bot keeps moving and fires on the move instead of stopping to fight
---(a move under fire); MovePinned = true: it moves on even while pinned by suppression (going to cover).
---@param p_Bot Bot
---@param p_Tag string
---@param p_Points table[] way-points ({ Position = Vec3, SpeedMode = BotMoveSpeeds, ... }), RouteBot's
---@param p_Options? { Manoeuvre: boolean?, MovePinned: boolean? }
function BotCommands:CommandBot(p_Bot, p_Tag, p_Points, p_Options)
	p_Bot._TargetPoint = nil
	p_Bot._NextTargetPoint = nil
	p_Bot.m_Zone = nil
	p_Bot.m_Border = nil
	p_Bot._FollowTargetPlayer = nil
	p_Bot._CommandFollow = nil
	p_Bot._RemoteWalk = {
		CommandId = 'tag:' .. tostring(p_Tag),
		Manoeuvre = p_Options ~= nil and p_Options.Manoeuvre == true or nil,
		MovePinned = p_Options ~= nil and p_Options.MovePinned == true or nil,
	}
	p_Bot._FollowWayPoints = p_Points
end

---Hand a bot CommandBot walked back to its normal AI.
---@param p_Bot Bot
function BotCommands:ReleaseBot(p_Bot)
	if p_Bot._RemoteWalk == nil then return end
	p_Bot._RemoteWalk = nil
	p_Bot._FollowWayPoints = {}
	local s_Soldier = p_Bot.m_Player and p_Bot.m_Player.soldier
	if s_Soldier ~= nil then
		pcall(p_Bot.TryEnterZoneAt, p_Bot, s_Soldier.worldTransform.trans)
	end
end

---Hand the bot back to its normal AI (only if it still carries p_CommandId, or any command when nil).
local function _Release(p_Bot, p_CommandId)
	-- a follow command: the bot follows a player instead of walking points (no _RemoteWalk)
	if p_Bot._CommandFollow ~= nil and (p_CommandId == nil or p_Bot._CommandFollow == _CommandId(p_CommandId)) then
		p_Bot._CommandFollow = nil
		p_Bot._FollowTargetPlayer = nil
		p_Bot._FollowWayPoints = {}
		if p_Bot.m_Player ~= nil then Events:Dispatch('FunBots:BotCommand', p_Bot.m_Player.id, 0) end
		return
	end
	if p_Bot._RemoteWalk == nil then return end
	if p_CommandId ~= nil and not _Carries(p_Bot, p_CommandId) then return end
	BotCommands.ReleaseBot(nil, p_Bot)
	if p_Bot.m_Player ~= nil then Events:Dispatch('FunBots:BotCommand', p_Bot.m_Player.id, 0) end
end

-- ─── Commands ───────────────────────────────────────────────────────────────

---Commands may arrive from another mod's Engine:Update; they are started in the bots' own update pass, where the
---ground raycast of a route is safe (from Engine:Update the server deadlocked).
function BotCommands:OnCommand(p_Command)
	self.m_Pending = self.m_Pending or {}
	self.m_Pending[#self.m_Pending + 1] = p_Command
end

function BotCommands:_StartPending()
	local s_Pending = self.m_Pending
	if s_Pending == nil or #s_Pending == 0 then return end
	self.m_Pending = {}
	for _, l_Command in ipairs(s_Pending) do
		local s_Ok, s_Error = pcall(self._Start, self, l_Command)
		if not s_Ok then
			m_Logger:Error('command ' .. tostring(l_Command and l_Command.id) .. ': ' .. tostring(s_Error))
			_Status(l_Command and _Id(l_Command.id), 'failed', 'fun-bots error: ' .. tostring(s_Error))
		end
	end
end

---False when a coordinate is NaN or infinite. One that is missing is fine here: not every command has a point.
local function _IsPoint(p_Point)
	for _, l_Axis in ipairs({ 'x', 'y', 'z' }) do
		local s_Value = tonumber(p_Point[l_Axis]) or 0
		if s_Value - s_Value ~= 0 then return false end
	end
	return true
end

function BotCommands:_Start(p_Command)
	local s_Id = _Id(p_Command.id)
	-- Before anything else: the bots keep the command they have.
	if not _IsPoint(p_Command) or (type(p_Command.cover) == 'table' and not _IsPoint(p_Command.cover)) then
		return _Status(s_Id, 'failed', 'the position is not a number')
	end
	local s_Bots, s_Total = _BotsFor(p_Command)
	if #s_Bots == 0 then
		local s_Why = 'all of its bots are dead'
		if s_Total == 0 then
			s_Why = p_Command.targetKind == 'unit' and 'that unit is not a bot' or 'no bots in that squad'
		end
		return _Status(s_Id, 'failed', s_Why)
	end

	if p_Command.kind == 'fire' then return self:_StartFire(p_Command, s_Bots, m_Utilities:GetTime()) end

	-- a bot carries one command: take these bots out of whatever command they had
	local s_Taken = {}
	for _, l_Bot in ipairs(s_Bots) do s_Taken[l_Bot] = true end
	for _, l_State in pairs(self.m_Commands) do
		for l_Index = #l_State.Bots, 1, -1 do
			if s_Taken[l_State.Bots[l_Index].Bot] then table.remove(l_State.Bots, l_Index) end
		end
	end

	if m_VehicleCommands:Start(p_Command, s_Id, s_Bots[1], m_Utilities:GetTime()) then return end

	if p_Command.kind == 'release' then
		for _, l_Bot in ipairs(s_Bots) do _Release(l_Bot, nil) end
		return _Status(s_Id, 'done', #s_Bots .. ' bots back on their own')
	end

	if p_Command.kind == 'hold' then
		for _, l_Bot in ipairs(s_Bots) do _Command(l_Bot, s_Id, {}) end
		return _Status(s_Id, 'done', #s_Bots .. ' bots holding')
	end

	if p_Command.kind == 'follow' then
		local s_LeaderId = math.tointeger(tonumber(p_Command.leader) or -1) or -1
		local s_Leader = PlayerManager:GetPlayerById(s_LeaderId)
		if s_Leader == nil or s_Leader.soldier == nil then return _Status(s_Id, 'failed', 'nobody alive to follow') end
		local s_Count = 0
		for _, l_Bot in ipairs(s_Bots) do
			if l_Bot.m_Player ~= s_Leader then
				l_Bot._RemoteWalk = nil
				m_BotManager:SetupBotFollowing(l_Bot, s_Leader, 0)
				l_Bot._CommandFollow = _CommandId(s_Id)
				Events:Dispatch('FunBots:BotCommand', l_Bot.m_Player.id, s_Id)
				s_Count = s_Count + 1
			end
		end
		return _Status(s_Id, 'done', s_Count .. ' bots following ' .. tostring(s_Leader.name))
	end

	if not POSITIONAL[p_Command.kind] then
		return _Status(s_Id, 'failed', 'command kind ' .. tostring(p_Command.kind) .. ' is not supported by fun-bots yet')
	end

	-- where to: regroup on the squad leader (any player, human or bot), everything else on the command's point
	local s_Centre = nil
	-- A point clicked on the 2D map has no height (0): _Ground supplies one, and routing ignores it.
	local s_Flat = false
	if p_Command.kind == 'regroup' then
		for _, l_Player in ipairs(PlayerManager:GetPlayersBySquad(p_Command.team, s_Bots[1].m_Player.squadId)) do
			if l_Player.isSquadLeader and l_Player.soldier ~= nil then
				s_Centre = l_Player.soldier.worldTransform.trans:Clone()
			end
		end
		if s_Centre == nil then s_Centre = s_Bots[1].m_Player.soldier.worldTransform.trans:Clone() end
	else
		s_Flat = p_Command.y == nil or p_Command.y == 0
		s_Centre = _Ground(p_Command.x, p_Command.y, p_Command.z)
		if s_Centre == nil then return _Status(s_Id, 'failed', 'no ground at that point') end
	end

	local s_Now = m_Utilities:GetTime()
	local s_State = { Id = s_Id, Kind = p_Command.kind, Bots = {}, Started = s_Now, Quiet = p_Command.quiet == true }
	local s_Options = p_Command.manoeuvre and { Manoeuvre = true, MovePinned = p_Command.pinned == true } or nil
	local s_Cover = type(p_Command.cover) == 'table' and p_Command.cover.x ~= nil and p_Command.cover or nil
	local s_Near = tonumber(p_Command.near) and math.min(END_RANGE, math.max(1.0, tonumber(p_Command.near))) or nil
	local s_Failures = {}
	local s_ShortNote = nil
	for l_Index, l_Bot in ipairs(s_Bots) do
		local s_Angle = (l_Index - 1) / #s_Bots * 2 * math.pi
		local s_End = s_Centre
		if #s_Bots > 1 then s_End = s_Centre + Vec3(math.cos(s_Angle) * SPREAD, 0, math.sin(s_Angle) * SPREAD) end
		local s_Low = false
		if s_Cover ~= nil then
			local s_Spot
			s_Spot, s_Low = self:_CoverNear(l_Bot.m_Player.id, s_End, s_Cover, s_Now)
			s_End = s_Spot or s_End
		end
		local s_Points, s_Reach, s_Note
		if p_Command.direct then
			s_Points, s_Reach = { { SpeedMode = BotMoveSpeeds.Sprint, Position = s_End } }, s_End
		else
			s_Points, s_Reach, s_Note = _Route(l_Bot, s_End, s_Flat)
		end
		if s_Points == nil then
			s_Failures[#s_Failures + 1] = s_Reach -- the reason
		else
			-- low cover hides a crouching soldier only: the last stretch into it crouched
			if s_Low and #s_Points > 0 then s_Points[#s_Points].SpeedMode = BotMoveSpeeds.SlowCrouch end
			_Command(l_Bot, s_Id, s_Points, s_Options)
			local s_Here = l_Bot.m_Player.soldier.worldTransform.trans:Clone()
			s_State.Bots[#s_State.Bots + 1] = { Bot = l_Bot, End = s_Reach, Target = s_End,
				Waypoint = s_Points[1], BestDistance = s_Points[1] and s_Here:Distance(s_Points[1].Position),
				AnchorTime = s_Now, Reroutes = 0, Crowd = 0, Near = s_Near, Flat = s_Flat, Options = s_Options }
			s_ShortNote = s_ShortNote or s_Note
		end
	end

	if #s_State.Bots == 0 then
		return _Status(s_Id, 'failed', s_Failures[1] or 'no route')
	end
	self.m_Commands[s_Id] = s_State
	local s_Note = #s_State.Bots .. ' bots en route'
	if s_ShortNote ~= nil then s_Note = s_Note .. ' (' .. s_ShortNote .. ')' end
	if #s_Failures > 0 then s_Note = s_Note .. ', ' .. #s_Failures .. ' without a route (' .. s_Failures[1] .. ')' end
	if not p_Command.quiet then m_Logger:Write('command ' .. tostring(s_Id) .. ' ' .. p_Command.kind .. ': ' .. s_Note) end
	_Status(s_Id, 'executing', s_Note)
end

function BotCommands:OnCancel(p_Id)
	p_Id = _Id(p_Id)
	if p_Id == nil then return end -- never "any command": that would free every commanded bot
	-- free every bot still carrying it, including ones from a finished move that now hold
	for _, l_Bot in ipairs(m_BotManager:GetBots()) do _Release(l_Bot, p_Id) end
	self.m_Commands[p_Id] = nil
end

function BotCommands:OnLevelDestroy()
	self.m_Commands = {}
	self.m_CoverTaken = {}
	self.m_Fire = {}
	m_JamFlow:OnLevelDestroy()
	m_VehicleCommands:OnLevelDestroy()
end

-- ─── Progress (PluginManager notify, every bot-manager update) ─────────────

---Launcher bots against enemy vehicles, every AT_CENSUS_EVERY s: per team, how many alive bots carry a rocket or
---AT missile, how many enemy ground vehicles are crewed, the closest such pair and how many pairs are within the
---launcher range (Config.MaxShootDistanceRocket). Attempt 37 ran 88 minutes with 0 AT shots; this says whether
---the two ever meet, before anything about aiming or firing is changed.
local AT_CENSUS_EVERY = 30.0

---Who sits in an armoured vehicle, for the log: per seat the bot, the part it aims, its target, on target or not, updates on the trigger.
local function _Crew(p_Vehicle)
	local s_Text = {}
	for l_Seat = 0, math.min(p_Vehicle.entryCount, 4) - 1 do
		local s_Player = p_Vehicle:GetPlayerInEntry(l_Seat)
		local s_Bot = s_Player ~= nil and m_BotManager:GetBotByName(s_Player.name) or nil
		if s_Bot ~= nil then
			s_Text[#s_Text + 1] = string.format('%d %s part %s target %s%s fired %d', l_Seat, s_Player.name, tostring(s_Bot._VehicleMovableId),
				tostring(s_Bot._ShootPlayer and s_Bot._ShootPlayer.name), s_Bot._VehicleReadyToShoot and ' aimed' or '', s_Bot._VehicleShots or 0)
		end
	end
	return table.concat(s_Text, '; ')
end

function BotCommands:_AtCensus()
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
				if m_Vehicles:IsArmoredVehicleType(m_Vehicles:FindOutVehicleType(s_Driver)) then
					m_Logger:Write(string.format('crew of the %s at (%.0f,%.0f): %s', s_Vehicles[#s_Vehicles].Name, s_C.transform.trans.x, s_C.transform.trans.z, _Crew(s_C)))
				end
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

---Bots that hold their place in a one-way passage step out of it: a leader who waited at its end for his stragglers kept
---the squads behind him in it.
function BotCommands:_ClearJams(p_Now)
	local s_Mesh = m_NavRoutes:WalkMesh()
	if s_Mesh == nil or p_Now - (self.m_FlowAt or -math.huge) < FLOW_CHECK then return end
	self.m_FlowAt = p_Now
	if m_JamFlow:Costs(s_Mesh, p_Now) == nil then return end
	for _, l_Bot in ipairs(m_BotManager:GetBots()) do
		local s_Soldier = l_Bot.m_Player ~= nil and l_Bot.m_Player.soldier or nil
		if s_Soldier ~= nil and l_Bot._RemoteWalk ~= nil and l_Bot._CommandFollow == nil and #l_Bot._FollowWayPoints == 0
			and l_Bot.m_Player.attachedControllable == nil then
			local s_Point = m_NavZones:Closest(s_Mesh, s_Soldier.worldTransform.trans)
			local s_Out = s_Point ~= nil and m_JamFlow:WayOut(s_Mesh, s_Point, p_Now) or nil
			if s_Out ~= nil then
				table.insert(s_Out, 1, s_Point)
				local s_Points = {}
				for _, l_Position in ipairs(m_NavZones:Positions(s_Mesh, s_Out)) do
					s_Points[#s_Points + 1] = { SpeedMode = BotMoveSpeeds.Normal, Position = l_Position.Position }
				end
				l_Bot._TargetPoint, l_Bot._NextTargetPoint = nil, nil
				l_Bot._FollowWayPoints = s_Points
			end
		end
	end
end

local ASIDE_AHEAD = 10.0 -- metres from a vehicle: a bot that only stands there steps out of its way...
local ASIDE_LINE = 2.5   -- ...when it stands this near the vehicle's line
local ASIDE_TO = 4.0     -- ...to this far from it
local ASIDE_SNAP = 1.5   -- metres: walkable ground this near to the place

---Bots of the driver's team that stand in front of or behind his vehicle step aside. They held the ground they were told to
---hold, a driver never runs over one that near, and so three of eleven rides stood before a waiting squad.
---@param p_Driver Bot
function BotCommands:_StepAside(p_Driver, p_Vehicle)
	local s_Mesh = m_NavZones:GetMesh()
	if s_Mesh == nil then return end
	local s_Here, s_Forward = p_Vehicle.transform.trans, p_Vehicle.transform.forward
	for _, l_Bot in ipairs(m_BotManager:GetBots()) do
		local s_Player = l_Bot.m_Player
		local s_Soldier = s_Player ~= nil and s_Player.soldier or nil
		if s_Soldier ~= nil and l_Bot ~= p_Driver and s_Player.teamId == p_Driver.m_Player.teamId and l_Bot._RemoteWalk ~= nil
			and l_Bot._CommandFollow == nil and #l_Bot._FollowWayPoints == 0 and s_Player.attachedControllable == nil then
			local s_Pos = s_Soldier.worldTransform.trans
			local s_Dx, s_Dz = s_Pos.x - s_Here.x, s_Pos.z - s_Here.z
			local s_Side = s_Dx * s_Forward.z - s_Dz * s_Forward.x
			if math.abs(s_Dx * s_Forward.x + s_Dz * s_Forward.z) < ASIDE_AHEAD and math.abs(s_Side) < ASIDE_LINE and math.abs(s_Pos.y - s_Here.y) < 3.0 then
				for _, l_Sign in ipairs(s_Side >= 0.0 and { 1, -1 } or { -1, 1 }) do
					local s_Move = l_Sign * ASIDE_TO - s_Side
					local s_To = Vec3(s_Pos.x + s_Forward.z * s_Move, s_Pos.y, s_Pos.z - s_Forward.x * s_Move)
					local s_Point = m_NavZones:Closest(s_Mesh, s_To)
					s_Point = s_Point ~= nil and s_Mesh.Points[s_Point] or nil
					if s_Point ~= nil and math.abs(s_Point.Y - s_Pos.y) < 1.0
						and math.sqrt((s_Point.X - s_To.x) ^ 2 + (s_Point.Z - s_To.z) ^ 2) < (s_Point.Clearance or 0.0) + ASIDE_SNAP then
						l_Bot._TargetPoint, l_Bot._NextTargetPoint = nil, nil
						l_Bot._FollowWayPoints = { { SpeedMode = BotMoveSpeeds.Normal, Position = Vec3(s_To.x, s_Point.Y, s_To.z) } }
						break
					end
				end
			end
		end
	end
end

function BotCommands:OnBotManagerPreUpdate(p_DeltaTime)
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

	m_VehicleCommands:Update(s_Now)

	-- covering fire runs out: the bot lets go of a target it still has from the command
	for l_Id, l_Fire in pairs(self.m_Fire or {}) do
		if s_Now >= l_Fire.Until or l_Fire.Bot._ShootPlayer ~= l_Fire.Target then
			self.m_Fire[l_Id] = nil
			if l_Fire.Bot._ShootPlayer ~= nil and l_Fire.Bot._ShootPlayer == l_Fire.Target then l_Fire.Bot:AbortAttack() end
		end
	end

	local s_Ok, s_Error = pcall(function() self:_ClearJams(s_Now) end)
	if not s_Ok then m_Logger:Write('one-way passages failed: ' .. tostring(s_Error)) end

	for l_Id, l_State in pairs(self.m_Commands) do
		local s_Walking, s_Arrived, s_Lost, s_Stuck = 0, 0, 0, 0
		for _, l_Entry in ipairs(l_State.Bots) do
			local s_Bot = l_Entry.Bot
			local s_Soldier = s_Bot.m_Player and s_Bot.m_Player.soldier
			if l_Entry.Lost then
				s_Lost = s_Lost + 1
			elseif l_Entry.Stuck then
				s_Stuck = s_Stuck + 1
			elseif s_Soldier == nil or not _Carries(s_Bot, l_Id) then
				l_Entry.Lost = true -- died (a respawn clears _RemoteWalk) or taken by another command
				s_Lost = s_Lost + 1
				if not l_State.Quiet then m_Logger:Write(string.format('command %s: lost %s (soldier=%s remoteWalk=%s)', tostring(l_Id),
					tostring(s_Bot.m_Player and s_Bot.m_Player.name), tostring(s_Soldier ~= nil),
					tostring(s_Bot._RemoteWalk and s_Bot._RemoteWalk.CommandId))) end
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
				local s_Next = s_Bot._FollowWayPoints[1]
				local s_Distance = s_Next and s_Here:Distance(s_Next.Position)
				local s_MapDistance = math.sqrt((s_Here.x - l_Entry.End.x) ^ 2 + (s_Here.z - l_Entry.End.z) ^ 2)
				if s_MapDistance <= (l_Entry.Near or END_RANGE) then
					l_Entry.Arrived = true
					s_Bot._FollowWayPoints = {} -- hold the spot
					s_Arrived = s_Arrived + 1
				elseif s_Next ~= nil and s_Next.EdgeFrom ~= nil and s_Now - (l_Entry.TurnedAt or -math.huge) > STUCK_TIME
					and m_JamFlow:IsAgainst(m_NavRoutes:WalkMesh(), s_Next, s_Now) then
					-- against the one-way: turn round, or take the other way
					l_Entry.TurnedAt, l_Entry.AnchorTime = s_Now, s_Now
					local s_Points = _Route(s_Bot, l_Entry.Target or l_Entry.End, l_Entry.Flat)
					if s_Points ~= nil then
						_Command(s_Bot, l_Id, s_Points, l_Entry.Options)
						l_Entry.Waypoint, l_Entry.BestDistance = nil, nil
					end
					s_Walking = s_Walking + 1
				elseif s_Next and (s_Next ~= l_Entry.Waypoint or s_Distance <= l_Entry.BestDistance - 1.0) then
					-- Circling and strafing can move a metre without advancing along the route.
					l_Entry.Waypoint, l_Entry.BestDistance, l_Entry.AnchorTime = s_Next, s_Distance, s_Now
					s_Walking = s_Walking + 1
				elseif s_Next ~= nil and s_Now - l_Entry.AnchorTime > STUCK_TIME and (l_Entry.Crowd or 0) < CROWD_WAITS
					and _MateAhead(s_Bot, s_Here, s_Next.Position) then
					-- the way is free but for others of the team: no penalty on the connection, no way round
					l_Entry.Crowd = (l_Entry.Crowd or 0) + 1
					local s_Flow = m_JamFlow:Report(m_NavRoutes:WalkMesh(), s_Next, m_BotManager:GetBots(), s_Now)
					if s_Flow ~= nil then
						m_Logger:Write(string.format('jam at (%.0f, %.0f, %.0f): one-way now, %s', s_Here.x, s_Here.y, s_Here.z, s_Flow))
					end
					l_Entry.AnchorTime = s_Now
					s_Walking = s_Walking + 1
					if l_Entry.Crowd == JAM_WAITS then
						-- the jam doesn't clear: another way, if there is one that does not lead through it again
						local s_Points = _Route(s_Bot, l_Entry.Target or l_Entry.End, l_Entry.Flat)
						local s_Same = s_Points == nil
						for _, l_Point in ipairs(s_Points or {}) do
							s_Same = s_Same or (l_Point.EdgeFrom ~= nil and l_Point.EdgeFrom == s_Next.EdgeFrom and l_Point.EdgeTo == s_Next.EdgeTo)
						end
						if not s_Same then
							_Command(s_Bot, l_Id, s_Points, l_Entry.Options)
							l_Entry.Waypoint, l_Entry.BestDistance = nil, nil
						end
					end
				elseif not s_Next or s_Now - l_Entry.AnchorTime > STUCK_TIME then
					-- No progress on this connection: give it up for everyone (penalty, removed once NavDynamic's
					-- raycast finds geometry in the way), and route the bot around it. After MAX_REROUTES it
					-- holds where it got to, and says so.
					if s_Next ~= nil and s_Next.EdgeFrom ~= nil and s_Next.EdgeTo ~= nil then
						local s_Mesh = m_NavRoutes:WalkMesh()
						if s_Mesh ~= nil then
							-- one of the mesh: there, the bots on their own ways avoid it too
							if math.max(s_Next.EdgeFrom, s_Next.EdgeTo) <= s_Mesh.MeshPoints then s_Mesh = m_NavZones:GetMesh() end
							m_NavZones:BlockEdge(s_Mesh, s_Next.EdgeFrom, s_Next.EdgeTo)
							if g_NavDynamic ~= nil then g_NavDynamic:ReportStuck(s_Mesh, s_Next.EdgeFrom, s_Next.EdgeTo) end
						end
					end
					l_Entry.Reroutes = (l_Entry.Reroutes or 0) + 1
					local s_Points = nil
					if l_Entry.Reroutes <= MAX_REROUTES then
						s_Points = _Route(s_Bot, l_Entry.Target or l_Entry.End, l_Entry.Flat)
					end
					if s_Points ~= nil then
						_Command(s_Bot, l_Id, s_Points, l_Entry.Options)
						l_Entry.Waypoint, l_Entry.BestDistance, l_Entry.AnchorTime = nil, nil, s_Now
						s_Walking = s_Walking + 1
						m_Logger:Write(string.format('command %s: %s stuck, rerouted (%d)', tostring(l_Id),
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
			self.m_Commands[l_Id] = nil
		elseif s_Walking == 0 then
			local s_Note = s_Arrived .. '/' .. s_Total .. ' arrived, holding'
			if s_Stuck > 0 then s_Note = s_Note .. ', ' .. s_Stuck .. ' stuck on the way' end
			if s_Lost > 0 then s_Note = s_Note .. ', ' .. s_Lost .. ' lost' end
			-- nobody got there: that is a failure, not "done"
			_Status(l_Id, s_Arrived > 0 and 'done' or 'failed', s_Note)
			self.m_Commands[l_Id] = nil -- the bots keep holding (their _RemoteWalk stays) until released
		elseif s_Now - l_State.Started > COMMAND_TIMEOUT then
			_Status(l_Id, s_Arrived > 0 and 'done' or 'failed',
				'timed out: ' .. s_Arrived .. '/' .. s_Total .. ' arrived, ' .. s_Stuck .. ' stuck')
			self.m_Commands[l_Id] = nil
		end
	end
end

m_VehicleCommands:Init({ Command = _Command, Carries = _Carries, Status = _Status,
	Route = function(p_Bot, p_End, p_Park) return BotCommands:RouteVehicle(p_Bot, p_End, p_Park) end,
	StepAside = function(p_Driver, p_Vehicle) return BotCommands:_StepAside(p_Driver, p_Vehicle) end })

if g_BotCommands == nil then
	---@type BotCommands
	g_BotCommands = BotCommands()
end

return g_BotCommands
