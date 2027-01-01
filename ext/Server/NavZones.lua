---@class NavZones
---@overload fun():NavZones
NavZones = class('NavZones')

-- The walking mesh of the level and the zones on it (capture points, MCOMs, bases, the spawns of the game). Bots walk
-- the mesh freely from point to point (Bot/BotZoneMovement.lua) instead of following waypoints; between areas of the
-- mesh they take the navigation paths (NavRoutes.lua). The mesh is made by the debug-server from a census of the level
-- (tools/debug-server/funbots_debug/census/navzones.py) and saved in the table <map>_navzones of mod.db, in one row
-- (name "@mesh", data: JSON):
--   points  { { x, y, z, clearance, cover, flags } }  flags: 1 = in a zone, 2 = indoors, 4 = crouch
--   edges   { { a, b, length, { corner, ... }, along, { jump, ... }, one way } }  a, b count from 0, corners { x, y, z }
--           between a and b; along waypoints (1): jumps are the corners (from 0) where the soldier who recorded them
--           jumped; one way (a jump down): 1 only from a to b, -1 only from b to a
--           (Neighbours: OneWay on the entry of the way it leads, Against on the other; searches from a point skip Against,
--           the ones out from a target - the costs to get there - skip OneWay)
--   attach  { { path, point, mesh-point, distance, { x, y, z }, { corner, ... } } }  junctions with the waypoints
--   vehicle { points, edges, attach }                 the mesh of the land vehicles (wide and open ground)
--   zones   { { name, kind, center, radius, inside = { points }, vehicleInside = { vehicle-points } } }
-- Zones overlap (rush: the bases of one stage lie at the MCOMs of another), the mesh doesn't: a zone is a view on the
-- mesh (the same points, connections and junctions) with its own name and points.

---@type NodeCollection
-- metres of clearance under which a vehicle edge is one vehicle at a time (bake rm21+ edge element 8; one lane)
local NARROW_EDGE = 2.0 -- rm21: 385 edges under 2.0 m incl. the RU bridge (1.7) and the US park exit (1.6); 3.5 m would be 39% of all
-- under this the driver holds the line tighter and slower (the RU bridge west exit, 2.2 m, cut by the 4 m reach)
local TIGHT_EDGE = 2.5
-- metres added to a vehicle route for a turn through a junction kink the bake lists (it has a bypass)
local TIGHT_TURN_PENALTY = 500.0
-- metres added to a vehicle route for a connection the bake only guessed (edge element 5 = 1: a gap of up to 20 m between
-- two pieces of drivable ground): one in three stuck vehicles on XP1_001 stood at one of them
local PORTAL_COST = 150.0
-- ... and for one through something only some classes break (a guardrail): it takes a run-up, seven armour drives ended there
local RAM_COST = 300.0
-- stuck this often in a guessed gap: closed for vehicles in this round. Many get through at the second try
local GAP_TRIES = 3
-- ... and a metre beside the road counts this much more than one on it, where the bake knows the roads (9th value of an
-- edge: how much of it lies on one): the street is taken unless the way over open ground is a third shorter
local OFFROAD_COST = 0.5
-- the bake says that the body of this class does not fit all along the edge (10th value, class bits): only without
-- another way this many metres longer
local SQUEEZE_COST = 200.0
-- the bake measures no more room than this on it: the obstacle itself is in the way
local RAM_CLEARANCE = 1.0
local m_NodeCollection = require('NodeCollection')
---@type Logger
local m_Logger = Logger('NavZones', Debug.Server.PATH)
-- the in-engine vehicle mesh check always reports (the module logger is quiet unless NavZones debugging is on)
local m_CheckLogger = Logger('NavZones', true)
---@type MinHeap
local m_Heap = require('__shared/Utils/MinHeap')

NavZoneFlags = {
	InZone = 1,
	Indoor = 2,
	Crouch = 4,
	-- A corner of a connection along waypoints where the soldier who recorded them jumped (Bot:UpdateZoneMovement).
	Jump = 8,
	-- a cover point (bake rm13+): placed against a solid face, its CoverLow/CoverHigh say which way it covers
	Cover = 16,
}

-- The row of the table with the mesh.
local MESH_ROW = '@mesh'
-- A junction is only used if its waypoint is still where the mesh was made for (the paths may have been edited).
local JUNCTION_TOLERANCE = 1.0
-- Points this far above or below a position are on another floor.
local FLOOR_HEIGHT = 1.5
-- Extra cost of a connection a bot got stuck on, per time (all bots avoid it then, until the level ends).
local BLOCKED_PENALTY = 50.0
-- Given up this many times, a connection is removed (until the level ends).
local REMOVE_AFTER = 3
-- Metres above or below an MCOM the bots walk around it (RandomPoint).
local MCOM_FLOOR = 3.0
-- A point of the zone of an MCOM whose way over the mesh to the floor of the MCOM is longer than this many times its
-- distance to the MCOM (at least MCOM_DETOUR_MIN metres) is not part of the zone (_TrimMcomZone).
local MCOM_DETOUR_FACTOR = 2.0
local MCOM_DETOUR_MIN = 20.0
-- Parts of the mesh with fewer points get no junctions (_LinkJunctions).
local MIN_PART = 10
-- Metres of a cell of the grid of the points (Closest).
local GRID_CELL = 8.0
-- Closest searches the grid ring by ring up to this many rings for a point on the same floor, then all points.
local GRID_MAX_RINGS = 16

---@class NavZonePoint
---@field Index integer
---@field Position Vec3
---@field X number the position as plain numbers: the searches read them often, an access of a Vec3 is a call into the
---engine
---@field Y number
---@field Z number
---@field Clearance number
---@field Cover integer
---@field Flags integer

---@class NavZoneJunction
---@field PathIndex integer
---@field PointIndex integer
---@field Position Vec3 where the waypoint was when the mesh was made
---@field Point integer the point of the mesh
---@field Corners Vec3[] the way from the point to the waypoint (around walls)
---@field Waypoint Waypoint|nil set by _LinkJunctions

---A zone, or the mesh itself (Name "@mesh"): zones share the tables of the mesh, only Name, Kind, Center, Radius and
---Inside are their own.
---@class NavZone
---@field Name string the objective
---@field Kind string capturepoint | mcom | base | mesh
---@field Center Vec3
---@field Radius number
---@field Points NavZonePoint[]
---@field Neighbours table<integer, { To: integer, Cost: number, Corners: Vec3[], Jumps: table<integer, boolean>|nil, Penalty: number, Removed: boolean|nil, OneWay: boolean|nil, Against: boolean|nil }[]>
---@field Inside integer[] the points in the zone (the mesh itself: none)
---@field InsideSet table<integer, boolean>
---@field Junctions NavZoneJunction[]
---@field Vehicle NavZone|nil the zone on the mesh of the land vehicles
---@field Part table<integer, integer> point -> number of its connected part (points of different parts have no way)
---@field PartSize table<integer, integer> part -> its points
---@field ByWaypoint table<string, NavZoneJunction> waypoint-ID -> junction, set by _LinkJunctions
---@field Mesh NavZone the mesh the zone is on
---@field Grid NavZoneGrid the points by cells (Closest)

---@class NavZoneGrid
---@field Cells table<integer, integer[]> cell-key -> points
---@field MinX integer
---@field MaxX integer
---@field MinZ integer
---@field MaxZ integer

function NavZones:__init()
	self:Clear()
end

function NavZones:Clear()
	self._WallScan = nil
	self._Verify = nil
	self._VerifyDone = nil
	self._WallScanStarted = nil
	self._GroundDump = nil
	self._GroundDumpDone = nil
	self._TerrainDump = nil
	self._TerrainDumpDone = nil
	---@type table<string, NavZone>
	self._Zones = {}
	---@type NavZone|nil
	self._Mesh = nil
	---@type NavZone|nil
	self._VehicleMesh = nil
	---point -> the zones it is in
	---@type table<integer, NavZone[]>
	self._PointZones = {}
	self._Count = 0
	-- Where players died in a damage area (electrified rails, fire): { Vec3 } (OnDamageAreaDeath).
	self._HazardDeaths = {}
	-- Points a bot was put onto and died at right after, without a killer (MarkDeadly): point -> true.
	self._DeadlyPoints = {}
	-- Where soldiers of each team were killed lately (OnKilled): team -> point -> metres the ways there cost more.
	self._Danger = {}
	self._DangerTime = nil
	-- Counts up whenever the danger changed (NavRoutes measures the ways of the team anew then).
	self._DangerVersion = (self._DangerVersion or 0) + 1
	-- Counts up whenever the mesh or its junctions change (NavRoutes builds its graph anew then).
	self._Version = (self._Version or 0) + 1
	-- Counts up whenever connections are removed as well (NavRoutes measures the ways anew then).
	self._Topology = (self._Topology or 0) + 1
	-- Counts up whenever a connection costs more (BlockEdge): the fields of NavRoutes include those costs.
	self._Penalties = (self._Penalties or 0) + 1
end

-- =============================================
-- Loading and saving
-- =============================================

---After the waypoints of the level are loaded.
function NavZones:OnLoadFinished()
	self:Clear()

	local s_Table = m_NodeCollection:GetMapName() .. '_navzones'
	if not SQL:Open() then
		m_Logger:Error('Failed to open SQL. ' .. SQL:Error())
		return
	end

	local s_Exists = SQL:Query("select name from sqlite_master where type='table' and name='" .. s_Table .. "'")
	-- A mesh made for the game mode actually played (a custom game mode's layout baked from the level's geometry
	-- by the offline nav bake) beats the mesh of the vanilla mode whose waypoints are borrowed for it
	-- (NodeEditor falls back to the level's conquest paths, so GetMapName names that mode).
	local s_Own = tostring(Globals.LevelName) .. '_' .. tostring(Globals.GameMode):gsub(' ', '_') .. '_navzones'
	if s_Own ~= s_Table then
		local s_OwnExists = SQL:Query("select name from sqlite_master where type='table' and name='" .. s_Own .. "'")
		if s_OwnExists and #s_OwnExists > 0 then
			m_Logger:Write('using the mesh of ' .. s_Own)
			s_Table = s_Own
			s_Exists = s_OwnExists
		end
	end
	-- A deathmatch mode without a mesh of its own: the one of Domination on the level, if any. It covers the whole level
	-- (the close quarters of XP2, where TDM, SDM and GunMaster are played as well); its zones are no objectives there
	-- (GameDirector:_InitObjectives), the bots roam it (Bot:_ZoneRoam). Not the mesh of conquest: it only covers the
	-- areas of the flags.
	if (not s_Exists or #s_Exists == 0) and (Globals.IsTdm or Globals.IsSdm or Globals.IsGm or Globals.IsScavenger) then
		local s_Domination = tostring(Globals.LevelName) .. '_Domination0_navzones'
		local s_Other = SQL:Query("select name from sqlite_master where type='table' and name='" .. s_Domination .. "'")
		if s_Other and #s_Other > 0 then
			s_Table = s_Domination
			s_Exists = s_Other
		end
	end
	self._MeshTable = s_Table
	if s_Exists and #s_Exists > 0 then
		local s_Rows = SQL:Query('SELECT name, data FROM ' .. s_Table) or {}
		for l_Index = 1, #s_Rows do
			if s_Rows[l_Index].name == MESH_ROW then
				local s_Ok, s_Data = pcall(json.decode, s_Rows[l_Index].data)
				if s_Ok and type(s_Data) == 'table' then
					self:_Build(s_Data)
				else
					m_Logger:Error('invalid mesh in ' .. s_Table)
				end
			end
		end
	end
	SQL:Close()

	local s_Junctions = self:_LinkJunctions()
	print('[NavZones] ' .. self._Count .. ' zones, ' .. (self._Mesh and #self._Mesh.Points or 0) .. ' points, '
		.. s_Junctions .. ' junctions for ' .. m_NodeCollection:GetMapName() .. ' from ' .. s_Table)
	-- the runtime side of a baked mesh (NavDynamic.lua is required after this file)
	if g_NavDynamic ~= nil then g_NavDynamic:OnMeshBuilt() end
end

---Takes over the mesh of the debug-server (DebugCommands "navzones_apply").
---@param p_Data table the mesh as in the table
---@param p_Save boolean also save it in mod.db
---@return integer zones, integer junctions
function NavZones:Apply(p_Data, p_Save)
	self:Clear()
	self:_Build(p_Data)
	local s_Junctions = self:_LinkJunctions()

	if p_Save then
		self:_Save(p_Data)
	end
	return self._Count, s_Junctions
end

---@param p_Data table
function NavZones:_Save(p_Data)
	local s_Table = m_NodeCollection:GetMapName() .. '_navzones'
	if not SQL:Open() then
		m_Logger:Error('Failed to open SQL. ' .. SQL:Error())
		return
	end

	SQL:Query('DROP TABLE IF EXISTS ' .. s_Table)
	SQL:Query('CREATE TABLE ' .. s_Table .. ' (name TEXT, data TEXT)')
	local s_Data = json.encode(p_Data):gsub("'", "''")
	SQL:Query('INSERT INTO ' .. s_Table .. " (name, data) VALUES ('" .. MESH_ROW .. "', '" .. s_Data .. "')")
	SQL:Close()
end

---Connected parts: a bot only goes where a way leads. Connections given up for good (Removed) don't connect. In place:
---the zones share the table.
---@param p_Mesh NavZone
local function _ComputeParts(p_Mesh)
	local s_Part = p_Mesh.Part
	for l_Point in pairs(s_Part) do
		s_Part[l_Point] = nil
	end
	local s_Sizes = p_Mesh.PartSize
	for l_Part in pairs(s_Sizes) do
		s_Sizes[l_Part] = nil
	end
	local s_PartCount = 0
	for l_Start = 1, #p_Mesh.Points do
		if s_Part[l_Start] == nil then
			s_PartCount = s_PartCount + 1
			s_Part[l_Start] = s_PartCount
			local s_Stack = { l_Start }
			while #s_Stack > 0 do
				local s_Current = table.remove(s_Stack)
				local s_Neighbours = p_Mesh.Neighbours[s_Current]
				for l_Index = 1, #s_Neighbours do
					local s_Next = s_Neighbours[l_Index].To
					if s_Part[s_Next] == nil and not s_Neighbours[l_Index].Removed then
						s_Part[s_Next] = s_PartCount
						s_Stack[#s_Stack + 1] = s_Next
					end
				end
			end
		end
	end
	for l_Point = 1, #p_Mesh.Points do
		s_Sizes[s_Part[l_Point]] = (s_Sizes[s_Part[l_Point]] or 0) + 1
	end
end

---@param p_Raw table|nil { x, y, z }
---@return Vec3
local function _Vec(p_Raw)
	p_Raw = p_Raw or {}
	return Vec3(tonumber(p_Raw[1]) or 0, tonumber(p_Raw[2]) or 0, tonumber(p_Raw[3]) or 0)
end

---@param p_X integer
---@param p_Z integer
---@return integer
local function _CellKey(p_X, p_Z)
	return (p_X + 32768) * 65536 + (p_Z + 32768)
end

---The points by cells of GRID_CELL metres (horizontally), for Closest.
---@param p_Points NavZonePoint[]
---@return NavZoneGrid
local function _BuildGrid(p_Points)
	local s_Grid = { Cells = {}, MinX = math.huge, MaxX = -math.huge, MinZ = math.huge, MaxZ = -math.huge }
	for l_Index = 1, #p_Points do
		local s_X = math.floor(p_Points[l_Index].X / GRID_CELL)
		local s_Z = math.floor(p_Points[l_Index].Z / GRID_CELL)
		local s_Key = _CellKey(s_X, s_Z)
		local s_Cell = s_Grid.Cells[s_Key]
		if s_Cell == nil then
			s_Cell = {}
			s_Grid.Cells[s_Key] = s_Cell
		end
		s_Cell[#s_Cell + 1] = l_Index
		s_Grid.MinX = math.min(s_Grid.MinX, s_X)
		s_Grid.MaxX = math.max(s_Grid.MaxX, s_X)
		s_Grid.MinZ = math.min(s_Grid.MinZ, s_Z)
		s_Grid.MaxZ = math.max(s_Grid.MaxZ, s_Z)
	end
	return s_Grid
end

---The points in the cells up to p_Range metres around the position (horizontally; some are farther away).
---@param p_Grid NavZoneGrid
---@param p_Position Vec3
---@param p_Range number
---@return integer[]
local function _PointsAround(p_Grid, p_Position, p_Range)
	local s_Result = {}
	local s_MinX = math.floor((p_Position.x - p_Range) / GRID_CELL)
	local s_MaxX = math.floor((p_Position.x + p_Range) / GRID_CELL)
	local s_MinZ = math.floor((p_Position.z - p_Range) / GRID_CELL)
	local s_MaxZ = math.floor((p_Position.z + p_Range) / GRID_CELL)
	for l_X = s_MinX, s_MaxX do
		for l_Z = s_MinZ, s_MaxZ do
			local s_Cell = p_Grid.Cells[_CellKey(l_X, l_Z)]
			if s_Cell ~= nil then
				for l_Index = 1, #s_Cell do
					s_Result[#s_Result + 1] = s_Cell[l_Index]
				end
			end
		end
	end
	return s_Result
end

---One mesh (points, edges, attach).
---@param p_Data table
---@param p_Vehicle? boolean the mesh of the vehicles
---@return NavZone
local function _ParseMesh(p_Data, p_Vehicle)
	---@type NavZone
	local s_Mesh = {
		Name = MESH_ROW,
		Kind = 'mesh',
		Center = Vec3(0, 0, 0),
		Radius = math.huge,
		Points = {},
		Neighbours = {},
		Inside = {},
		InsideSet = {},
		Junctions = {},
		Part = {},
		PartSize = {},
		ByWaypoint = {},
	}
	s_Mesh.Mesh = s_Mesh

	local s_Points = p_Data.points or {}
	for l_Index = 1, #s_Points do
		local l_Point = s_Points[l_Index]
		local s_X, s_Y, s_Z = tonumber(l_Point[1]) or 0.0, tonumber(l_Point[2]) or 0.0, tonumber(l_Point[3]) or 0.0
		s_Mesh.Points[l_Index] = {
			Index = l_Index,
			Position = Vec3(s_X, s_Y, s_Z),
			X = s_X,
			Y = s_Y,
			Z = s_Z,
			Clearance = tonumber(l_Point[4]) or 0,
			Cover = math.floor(tonumber(l_Point[5]) or 0),
			Flags = math.floor(tonumber(l_Point[6]) or 0),
			-- directional cover (bake rm12+): bit b = direction b, 45 degree steps from +x toward +z;
			-- LOW hides a crouching soldier, HIGH a standing one. Older bakes: both 0.
			CoverLow = math.floor(tonumber(l_Point[7]) or 0),
			CoverHigh = math.floor(tonumber(l_Point[8]) or 0),
		}
		s_Mesh.Neighbours[l_Index] = {}
	end
	s_Mesh.Grid = _BuildGrid(s_Mesh.Points)

	local s_Edges = p_Data.edges or {}
	-- Per vehicle class (the bake's vehicle section): classes
	-- [{bit, name, vehicles}] and edgeMasks {"<0-based edge index>": bits}; an edge without a mask is open to
	-- every class. A masked edge passes something only some classes break by driving into it (XP1_001: the
	-- guardrail and razor wire IFVs and tanks break, transports do not), from the level's material grid.
	local s_Masks = type(p_Data.edgeMasks) == 'table' and p_Data.edgeMasks or {}
	if type(p_Data.classes) == 'table' then s_Mesh.Classes = p_Data.classes end
	-- kinks at junctions no wheeled vehicle drives (bake rm24+ vehicle.tightTurns: [junction, edge in, edge out,
	-- bypass, class bits], 0-based): the turn in -> junction -> out is penalised for those classes, so they take the
	-- bypass; without the bits (older bakes) for every class
	if type(p_Data.tightTurns) == 'table' and #p_Data.tightTurns > 0 then
		s_Mesh.TightTurns = {}
		for _, l_Turn in ipairs(p_Data.tightTurns) do
			local s_Junction = math.floor(tonumber(l_Turn[1]) or -1)
			local s_In, s_Out = s_Edges[(tonumber(l_Turn[2]) or -2) + 1], s_Edges[(tonumber(l_Turn[3]) or -2) + 1]
			if s_In ~= nil and s_Out ~= nil then
				local s_A = (math.floor(s_In[1]) == s_Junction) and math.floor(s_In[2]) or math.floor(s_In[1])
				local s_B = (math.floor(s_Out[1]) == s_Junction) and math.floor(s_Out[2]) or math.floor(s_Out[1])
				-- 1-based point indices, both directions of travel
				local s_Bits = math.floor(tonumber(l_Turn[5]) or -1)
				for _, l_Key in ipairs({ (s_A + 1) .. '>' .. (s_Junction + 1) .. '>' .. (s_B + 1), (s_B + 1) .. '>' .. (s_Junction + 1) .. '>' .. (s_A + 1) }) do
					s_Mesh.TightTurns[l_Key] = (s_Mesh.TightTurns[l_Key] or 0) | s_Bits
				end
			end
		end
	end
	for l_Index = 1, #s_Edges do
		local l_Edge = s_Edges[l_Index]
		local s_Mask = tonumber(s_Masks[tostring(l_Index - 1)])
		local s_A = math.floor(l_Edge[1]) + 1
		local s_B = math.floor(l_Edge[2]) + 1
		if s_Mesh.Points[s_A] ~= nil and s_Mesh.Points[s_B] ~= nil then
			local s_Corners = {}
			local s_Reversed = {}
			local s_Raw = l_Edge[4] or {}
			for l_Corner = 1, #s_Raw do
				s_Corners[l_Corner] = _Vec(s_Raw[l_Corner])
			end
			for l_Corner = #s_Corners, 1, -1 do
				s_Reversed[#s_Reversed + 1] = s_Corners[l_Corner]
			end
			-- Corners to jump at, as indices of the corners in each direction.
			local s_Jumps = nil
			local s_JumpsReversed = nil
			if type(l_Edge[6]) == 'table' and #l_Edge[6] > 0 then
				s_Jumps = {}
				s_JumpsReversed = {}
				for l_Jump = 1, #l_Edge[6] do
					local s_Corner = math.floor(l_Edge[6][l_Jump]) + 1
					s_Jumps[s_Corner] = true
					s_JumpsReversed[#s_Corners - s_Corner + 1] = true
				end
			end
			local s_Cost = tonumber(l_Edge[3]) or s_Mesh.Points[s_A].Position:Distance(s_Mesh.Points[s_B].Position)
			-- A jump down: one way only.
			local s_OneWay = tonumber(l_Edge[7]) or 0
			-- the minimum lateral clearance along the edge (bake rm21+): under NARROW_EDGE one vehicle at a time
			-- (a plugin's narrow-passage claims); the id is the edge's index in the file
			local s_Clearance = tonumber(l_Edge[8])
			local s_Unsure = nil -- so many times stuck here: there is no way through (VehicleCommands:WreckDanger)
			local s_Squeeze = 0
			if p_Vehicle then
				local s_Road = tonumber(l_Edge[9])
				s_Squeeze = tonumber(l_Edge[10]) or 0
				if s_Road ~= nil then s_Cost = s_Cost * (1.0 + OFFROAD_COST * (1.0 - math.min(1.0, s_Road))) end
				if tonumber(l_Edge[5]) == 1 then s_Cost, s_Unsure = s_Cost + PORTAL_COST, GAP_TRIES end
				if s_Mask ~= nil and s_OneWay == 0 and s_Clearance ~= nil and s_Clearance < RAM_CLEARANCE then
					-- no narrow passage: at walking pace the obstacle does not break
					s_Cost, s_Clearance, s_Unsure = s_Cost + RAM_COST, nil, 1
				end
			end
			-- keyed by the edge's two points, not its index: rm22 appends transport-only one-way copies of edges, and
			-- a copy and its original are the same lane
			local s_Narrow = (s_Clearance ~= nil and s_Clearance < NARROW_EDGE) and (math.min(s_A, s_B) .. ':' .. math.max(s_A, s_B)) or nil
			-- tight (under TIGHT_EDGE, or a vehicle's way through a gap): the driver holds the line and slows, without a one-at-a-time claim
			local s_Tight = (s_Clearance ~= nil and s_Clearance < TIGHT_EDGE) or (p_Vehicle and tonumber(l_Edge[5]) == 1) or nil
			table.insert(s_Mesh.Neighbours[s_A], { To = s_B, Cost = s_Cost, Corners = s_Corners, Jumps = s_Jumps, Penalty = 0.0,
				OneWay = s_OneWay == 1 or nil, Against = s_OneWay == -1 or nil, Mask = s_Mask, Narrow = s_Narrow, Tight = s_Tight, Clearance = s_Clearance, Unsure = s_Unsure, Squeeze = s_Squeeze ~= 0 and s_Squeeze or nil })
			table.insert(s_Mesh.Neighbours[s_B],
				{ To = s_A, Cost = s_Cost, Corners = s_Reversed, Jumps = s_JumpsReversed, Penalty = 0.0,
					OneWay = s_OneWay == -1 or nil, Against = s_OneWay == 1 or nil, Mask = s_Mask, Narrow = s_Narrow, Tight = s_Tight, Clearance = s_Clearance, Unsure = s_Unsure, Squeeze = s_Squeeze ~= 0 and s_Squeeze or nil })
		end
	end

	local s_Attach = p_Data.attach or {}
	for l_Index = 1, #s_Attach do
		local l_Entry = s_Attach[l_Index]
		local s_Corners = {}
		local s_RawCorners = type(l_Entry[6]) == 'table' and l_Entry[6] or {}
		for l_Corner = 1, #s_RawCorners do
			s_Corners[l_Corner] = _Vec(s_RawCorners[l_Corner])
		end
		s_Mesh.Junctions[#s_Mesh.Junctions + 1] = {
			PathIndex = math.floor(l_Entry[1]),
			PointIndex = math.floor(l_Entry[2]),
			Point = math.floor(l_Entry[3]) + 1,
			Position = _Vec(l_Entry[5]),
			Corners = s_Corners,
		}
	end

	_ComputeParts(s_Mesh)
	return s_Mesh
end

---A zone: a view on the mesh with its own name and points.
---@param p_Mesh NavZone
---@param p_Data table one zone as in the mesh
---@param p_Inside table|nil its points, counted from 0
---@return NavZone
local function _ZoneOn(p_Mesh, p_Data, p_Inside)
	---@type NavZone
	local s_Zone = {
		Name = tostring(p_Data.name),
		Kind = tostring(p_Data.kind),
		Center = _Vec(p_Data.center),
		Radius = tonumber(p_Data.radius) or 30.0,
		Points = p_Mesh.Points,
		Neighbours = p_Mesh.Neighbours,
		Inside = {},
		InsideSet = {},
		Junctions = p_Mesh.Junctions,
		Part = p_Mesh.Part,
		PartSize = p_Mesh.PartSize,
		ByWaypoint = p_Mesh.ByWaypoint,
		Grid = p_Mesh.Grid,
		Mesh = p_Mesh,
	}
	for l_Index = 1, #(p_Inside or {}) do
		local s_Point = math.floor(p_Inside[l_Index]) + 1
		if p_Mesh.Points[s_Point] ~= nil then
			s_Zone.Inside[#s_Zone.Inside + 1] = s_Point
			s_Zone.InsideSet[s_Point] = true
		end
	end
	return s_Zone
end

---The zone of an MCOM is a circle: it also takes points of a floor far above or below that lead to the MCOM only over a
---long way round (XP4_Quake MCOM 2: an upper floor 10 m above it, 78 m over the mesh). Bots there were in the zone and
---walked around only where the mesh leads straight (_ZoneNewGoal): they stood up there and were sent to arm the MCOM from
---there. Those points are left out: the bots go on to the zone over the mesh. Unchanged if no point is on the floor of
---the MCOM.
---@param p_Zone NavZone
---@return integer points left out
local function _TrimMcomZone(p_Zone)
	local s_Points = p_Zone.Points
	local s_Center = p_Zone.Center
	local s_Costs = {}
	local s_Heap = m_Heap.New()
	for l_Index = 1, #p_Zone.Inside do
		local l_Point = p_Zone.Inside[l_Index]
		if math.abs(s_Points[l_Point].Y - s_Center.y) <= MCOM_FLOOR then
			s_Costs[l_Point] = 0.0
			m_Heap.Push(s_Heap, 0.0, l_Point)
		end
	end
	if s_Heap.Size == 0 then
		return 0
	end
	-- The longest way a point of the zone may have.
	local s_Limit = math.max(MCOM_DETOUR_MIN, MCOM_DETOUR_FACTOR * p_Zone.Radius)
	local s_Closed = {}
	while s_Heap.Size > 0 do
		local s_Cost, s_Current = m_Heap.Pop(s_Heap)
		if not s_Closed[s_Current] then
			s_Closed[s_Current] = true
			local s_Neighbours = p_Zone.Neighbours[s_Current]
			for l_Index = 1, #s_Neighbours do
				local l_Edge = s_Neighbours[l_Index]
				local s_New = s_Cost + l_Edge.Cost
				if s_New <= s_Limit and s_New < (s_Costs[l_Edge.To] or math.huge) then
					s_Costs[l_Edge.To] = s_New
					m_Heap.Push(s_Heap, s_New, l_Edge.To)
				end
			end
		end
	end
	local s_Inside = {}
	local s_InsideSet = {}
	for l_Index = 1, #p_Zone.Inside do
		local l_Point = p_Zone.Inside[l_Index]
		local s_DeltaX = s_Points[l_Point].X - s_Center.x
		local s_DeltaZ = s_Points[l_Point].Z - s_Center.z
		local s_Allowed = math.max(MCOM_DETOUR_MIN, MCOM_DETOUR_FACTOR * math.sqrt(s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ))
		if (s_Costs[l_Point] or math.huge) <= s_Allowed then
			s_Inside[#s_Inside + 1] = l_Point
			s_InsideSet[l_Point] = true
		end
	end
	local s_Dropped = #p_Zone.Inside - #s_Inside
	p_Zone.Inside = s_Inside
	p_Zone.InsideSet = s_InsideSet
	return s_Dropped
end

---@param p_Data table the mesh as in the table (version 2)
function NavZones:_Build(p_Data)
	self._Mesh = _ParseMesh(p_Data)
	-- A baked mesh (the offline nav bake) says which connections exist only once a destructible obstacle
	-- is gone ("latent") and which placements carry each connection: NavDynamic switches them at runtime.
	self._Dynamic = type(p_Data.dynamic) == 'table' and p_Data.dynamic or nil
	if type(p_Data.vehicle) == 'table' then
		local s_Vehicle = _ParseMesh(p_Data.vehicle, true)
		if #s_Vehicle.Points > 0 then
			self._VehicleMesh = s_Vehicle
		end
	end

	local s_Zones = p_Data.zones or {}
	for l_Index = 1, #s_Zones do
		local l_Data = s_Zones[l_Index]
		local s_Zone = _ZoneOn(self._Mesh, l_Data, l_Data.inside)
		if s_Zone.Kind == 'mcom' then
			local s_Dropped = _TrimMcomZone(s_Zone)
			if s_Dropped > 0 then
				m_Logger:Write(s_Zone.Name .. ': ' .. s_Dropped .. ' points of another floor left out')
			end
		end
		if self._VehicleMesh ~= nil then
			s_Zone.Vehicle = _ZoneOn(self._VehicleMesh, l_Data, l_Data.vehicleInside)
		end
		if self._Zones[s_Zone.Name] == nil then
			self._Zones[s_Zone.Name] = s_Zone
			self._Count = self._Count + 1
			for l_Point = 1, #s_Zone.Inside do
				local s_List = self._PointZones[s_Zone.Inside[l_Point]] or {}
				s_List[#s_List + 1] = s_Zone
				self._PointZones[s_Zone.Inside[l_Point]] = s_List
			end
		else
			m_Logger:Warning('two zones named ' .. s_Zone.Name)
		end
	end
end

---Finds the waypoints of the junctions. Junctions whose waypoint moved or is gone are dropped.
---@return integer junctions
function NavZones:_LinkJunctions()
	local s_Paths = m_NodeCollection:GetPaths()
	local s_Count = 0

	local function _Link(p_Mesh)
		-- Not onto an island of the mesh (a few points the census measured apart): no route leads on from there, the
		-- bots went back and forth between it and their path.
		local s_PartSize = p_Mesh.PartSize
		local s_Valid = {}
		for l_Index = 1, #p_Mesh.Junctions do
			local l_Junction = p_Mesh.Junctions[l_Index]
			local s_Waypoints = s_Paths[l_Junction.PathIndex]
			local s_Waypoint = s_Waypoints and s_Waypoints[l_Junction.PointIndex]
			if s_Waypoint ~= nil and p_Mesh.Points[l_Junction.Point] ~= nil
				and (s_PartSize[p_Mesh.Part[l_Junction.Point]] or 0) >= MIN_PART
				and s_Waypoint.Position:Distance(l_Junction.Position) <= JUNCTION_TOLERANCE then
				l_Junction.Waypoint = s_Waypoint
				s_Valid[#s_Valid + 1] = l_Junction
				p_Mesh.ByWaypoint[s_Waypoint.ID] = l_Junction
				s_Count = s_Count + 1
			end
		end
		-- In place: the zones share the list.
		for l_Index = #p_Mesh.Junctions, 1, -1 do
			p_Mesh.Junctions[l_Index] = nil
		end
		for l_Index = 1, #s_Valid do
			p_Mesh.Junctions[l_Index] = s_Valid[l_Index]
		end
	end

	if self._Mesh ~= nil then
		_Link(self._Mesh)
	end
	if self._VehicleMesh ~= nil then
		_Link(self._VehicleMesh)
	end
	self._Version = self._Version + 1
	return s_Count
end

-- =============================================
-- Queries
-- =============================================

---The connected parts of a mesh made outside of here (NavRoutes:WalkMesh).
---@param p_Mesh NavZone
function NavZones:ComputeParts(p_Mesh)
	_ComputeParts(p_Mesh)
end

---@param p_Name string the objective
---@return NavZone|nil
function NavZones:GetZone(p_Name)
	return self._Zones[p_Name]
end

---@return integer changes whenever the networks or their junctions change
function NavZones:GetVersion()
	return self._Version
end

---@return integer counts up when the mesh changes or a connection is removed (BlockEdge)
function NavZones:GetTopology()
	return self._Topology
end

---@return integer counts up when a connection was given up (BlockEdge)
function NavZones:GetPenalties()
	return self._Penalties
end

---The mod.db table the mesh was read from (NavDynamic keeps what it learned next to it).
---@return string|nil
function NavZones:GetMeshTable()
	return self._MeshTable
end

---The dynamic section of a baked mesh (latent connections, carriers), nil for a census mesh.
---@return table|nil
function NavZones:GetDynamic()
	return self._Dynamic
end

---The connection from p_A to p_B (one direction), nil if there is none.
---@param p_Zone NavZone
---@param p_A integer
---@param p_B integer
---@return table|nil
function NavZones:EdgeBetween(p_Zone, p_A, p_B)
	local s_Neighbours = p_Zone.Neighbours[p_A] or {}
	for l_Index = 1, #s_Neighbours do
		if s_Neighbours[l_Index].To == p_B then return s_Neighbours[l_Index] end
	end
	return nil
end

---Adds a connection between two points of the mesh (both directions): a latent connection whose obstacle is
---gone (NavDynamic). p_Corners are Vec3 from p_A towards p_B.
---@param p_Zone NavZone
---@param p_A integer
---@param p_B integer
---@param p_Cost number
---@param p_Corners Vec3[]
---@return boolean added
function NavZones:AddEdge(p_Zone, p_A, p_B, p_Cost, p_Corners)
	local s_Mesh = p_Zone.Mesh
	if s_Mesh.Points[p_A] == nil or s_Mesh.Points[p_B] == nil or self:EdgeBetween(s_Mesh, p_A, p_B) ~= nil then
		return false
	end
	local s_Reversed = {}
	for l_Corner = #p_Corners, 1, -1 do s_Reversed[#s_Reversed + 1] = p_Corners[l_Corner] end
	table.insert(s_Mesh.Neighbours[p_A], { To = p_B, Cost = p_Cost, Corners = p_Corners, Penalty = 0.0 })
	table.insert(s_Mesh.Neighbours[p_B], { To = p_A, Cost = p_Cost, Corners = s_Reversed, Penalty = 0.0 })
	self._Topology = self._Topology + 1
	_ComputeParts(s_Mesh)
	m_Logger:Write('connection ' .. p_A .. '-' .. p_B .. ' opened')
	return true
end

---Takes the penalties off a connection and puts it back if it was removed: the way is clear again (NavDynamic).
---@param p_Zone NavZone
---@param p_A integer
---@param p_B integer
---@return boolean restored (it was removed)
function NavZones:Unblock(p_Zone, p_A, p_B)
	local s_Mesh = p_Zone.Mesh
	local s_Restored = false
	for _, l_Pair in ipairs({ { p_A, p_B }, { p_B, p_A } }) do
		local l_Edge = self:EdgeBetween(s_Mesh, l_Pair[1], l_Pair[2])
		if l_Edge ~= nil then
			if l_Edge.Removed then s_Restored = true end
			l_Edge.Removed = nil
			l_Edge.Penalty = 0.0
		end
	end
	if s_Restored then
		self._Topology = self._Topology + 1
		_ComputeParts(s_Mesh)
		m_Logger:Write('connection ' .. p_A .. '-' .. p_B .. ' restored')
	end
	return s_Restored
end

---The mesh (a zone without name and points of its own). nil without mesh.
---@return NavZone|nil
---The vehicle mesh (the bake's `vehicle` section), nil without one.
-- ─── in-engine verification of the baked meshes ─────────────────────────────
-- The meshes come from the offline bake, which must see what the engine sees:
-- the level, a mod's custom level built on it, their collision and the terrain. This VERIFIES that once per
-- level and changes nothing: every walk and vehicle point is probed for the engine's ground and every vehicle
-- edge is rayed for static faces; disagreements are logged with their reason and position ('nav verify ...').
-- A non-empty report means the bake is wrong and is fixed there. Earlier versions moved points and removed
-- edges here; that hid bake defects (a whole custom layout missing from the bake's source) for weeks.
local VEHICLE_RAY_HEIGHT = 0.5
local VEHICLE_RAY_HEIGHTS = { 0.5, 1.5 } -- kerb height and body height (a Humvee is 1.9 m tall)
local VEHICLE_HALF_WIDTH = 1.2 -- a vehicle's half width: the flank rays
local VEHICLE_WALL_NORMAL_Y = 0.6
local VERIFY_PER_CALL = 200
local VERIFY_HEIGHT_TOLERANCE = 1.0 -- a point more than this off the engine's ground is a disagreement
local VERIFY_REPORT_LINES = 40
-- the bake's cover directions as unit vectors (bit b = 45 degree steps from +x toward +z); declared before the
-- verifier that uses them (after it, Lua read a nil global and the whole check failed in attempt 42)
-- the bake's cover directions as unit vectors (bit b)
-- the bake's cover reaches (rm14+): a face counts within COVER_HIT, LOW needs the line clear at 1.7 m to COVER_CLEAR
local COVER_HIT, COVER_CLEAR, COVER_SAMPLE = 1.5, 1.85, 8
-- the bake (rm15+) marks a face only within 1.3 m, a margin inside COVER_HIT: missed cover counts only that close
local COVER_MISS = 1.3
local COVER_DIRS = { { 1, 0 }, { 0.7071, 0.7071 }, { 0, 1 }, { -0.7071, 0.7071 }, { -1, 0 }, { -0.7071, -0.7071 }, { 0, -1 }, { 0.7071, -0.7071 } }

-- Ground truth for a base: after the edge check, every 2 m cell of these boxes is probed for the ground and
-- rayed 2 m along +x and +z at VEHICLE_RAY_HEIGHT; the hit points are logged ('vehicle wall scan: x,z ...') and
-- render over the minimap as the walls the engine actually has. The US vehicle park on XP1_001 exists in no
-- offline source; its exit was found by this scan, not by guessing. {x0, z0, x1, z1, ground y}.
local VEHICLE_WALL_SCAN = {
	-- US park, RU park, the US overpass foot (4 of 5 US rides of attempt 16 ended at (60,164,313)), the two
	-- RU stall spots of attempt 17 ((20,157,-409) 208 m and (15,150,-254) 100 m short of their objectives)
	XP1_001 = { { 180, 320, 310, 460, 165 }, { 200, -330, 290, -180, 154 }, { 20, 230, 100, 345, 165 },
		{ -10, -440, 50, -380, 157 }, { -15, -290, 45, -225, 150 },
		{ -50, 120, 5, 200, 150 }, { -60, 15, -30, 50, 148 } }, -- the highway-to-city crossing and the way into the centre (attempt 32)
}
local VEHICLE_WALL_SCAN_STEP = 2.0
local VEHICLE_WALL_SCAN_PER_CALL = 100

local function _StaticWallHit(p_Hits)
	if p_Hits == nil or #p_Hits == 0 then return nil end
	local s_Hit = p_Hits[1]
	if s_Hit.rigidBody == nil then return nil end -- terrain
	local s_Ok, s_Kind = pcall(function() return s_Hit.rigidBody.typeInfo.name end)
	if not s_Ok or type(s_Kind) ~= 'string' then return nil end
	if s_Kind:find('Vehicle') or s_Kind:find('Soldier') or s_Kind:find('Character') then return nil end
	-- a dynamic body (a parked vehicle, a prop that gets pushed) is not the level: it blocked the RU yard's
	-- only exit on XP1_001 at level load and would have for the whole round
	if s_Kind:find('Dynamic') then return nil end
	if s_Hit.normal ~= nil and math.abs(s_Hit.normal.y) >= VEHICLE_WALL_NORMAL_Y then return nil end -- a surface, not a face
	return s_Kind, s_Hit.position
end

---Rays a chain of segments at VEHICLE_RAY_HEIGHT: the centre line and both flanks at p_HalfWidth.
---@return string|nil kind, Vec3|nil where, boolean centreHit, integer rays
local function _EdgeHit(p_Chain, p_HalfWidth, p_Flags)
	local s_Rays = 0
	for l_Index = 1, #p_Chain - 1 do
		local s_A, s_B = p_Chain[l_Index], p_Chain[l_Index + 1]
		local s_Dx, s_Dz = s_B.x - s_A.x, s_B.z - s_A.z
		local s_Len = math.max(0.01, math.sqrt(s_Dx * s_Dx + s_Dz * s_Dz))
		local s_Nx, s_Nz = -s_Dz / s_Len * p_HalfWidth, s_Dx / s_Len * p_HalfWidth
		for l_Side = -1, 1 do
			for _, l_Height in ipairs(VEHICLE_RAY_HEIGHTS) do
				local s_From = Vec3(s_A.x + s_Nx * l_Side, s_A.y + l_Height, s_A.z + s_Nz * l_Side)
				local s_To = Vec3(s_B.x + s_Nx * l_Side, s_B.y + l_Height, s_B.z + s_Nz * l_Side)
				s_Rays = s_Rays + 1
				local s_Ok, s_Hits = pcall(function() return RaycastManager:CollisionRaycast(s_From, s_To, 1, 0, p_Flags) end)
				if s_Ok then
					local s_Kind, s_Where = _StaticWallHit(s_Hits)
					if s_Kind ~= nil then return s_Kind, s_Where, l_Side == 0, s_Rays end
				end
			end
		end
	end
	return nil, nil, false, s_Rays
end

-- ─── the engine's terrain for the bake (Registry.BOT.NAV_GROUND_DUMP) ─────────
-- Where the level's terrain data has no node finer than the bake can read (XP1_001: x 0..512, z 0..512 has only
-- the depth-2 node, 4 m samples, while the engine's ground there has finer detail no resource we can decode
-- carries), the bake takes its heights from the engine's own terrain, measured here: per grid cell a ray down
-- from 400 m; a hit on anything but terrain is passed through (rays from 0.3 m under it) until the terrain
-- answers. Per grid row, lines of up to 100 values: 'terrain truth: <level> <x0> <z> <step> <first column> h,h,...'
-- (blank = no terrain hit).
-- {x0, z0, x1, z1, step}
local TERRAIN_DUMP = { XP1_001 = { { 0, 0, 512, 512, 1.0 } } }
local TERRAIN_DUMP_PER_CALL = 400

---One budgeted step of the terrain dump; true when done (or nothing configured for this level).
function NavZones:_TerrainDumpStep()
	if self._TerrainDumpDone then return true end
	local s_T = self._TerrainDump
	if s_T == nil then
		local s_LevelOk, s_Level = pcall(function() return SharedUtils:GetLevelName() or '' end)
		local s_Boxes = nil
		for l_Name, l_List in pairs(TERRAIN_DUMP) do
			if s_LevelOk and s_Level:find(l_Name, 1, true) then s_Boxes = l_List; s_T = { Level = l_Name } end
		end
		if s_Boxes == nil then self._TerrainDumpDone = true; return true end
		s_T.Boxes, s_T.Box, s_T.I, s_T.J, s_T.Row, s_T.Cells, s_T.Since = s_Boxes, 1, 0, 0, {}, 0, Utilities:GetTime()
		self._TerrainDump = s_T
	end
	local s_Flags = RayCastFlags.DontCheckWater | RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll
	local function isTerrain(p_Hit)
		if p_Hit.rigidBody == nil then return true end
		local s_Ok, s_Name = pcall(function() return p_Hit.rigidBody.typeInfo.name end)
		return s_Ok and type(s_Name) == 'string' and s_Name:find('Terrain') ~= nil
	end
	for _ = 1, TERRAIN_DUMP_PER_CALL do
		local s_Box = s_T.Boxes[s_T.Box]
		if s_Box == nil then
			m_CheckLogger:Write(string.format('terrain truth done: %d cells, %.1f s', s_T.Cells, Utilities:GetTime() - s_T.Since))
			self._TerrainDumpDone = true
			return true
		end
		local s_Step = s_Box[5]
		local s_X = s_Box[1] + s_T.I * s_Step
		local s_Z = s_Box[2] + s_T.J * s_Step
		if s_X > s_Box[3] then
			-- 100 values per line with the column they start at: the server log truncates long lines (513 values
			-- arrived as 135 in the first measurement)
			for l_First = 1, #s_T.Row, 100 do
				m_CheckLogger:Write(string.format('terrain truth: %s %.2f %.2f %.2f %d %s', s_T.Level, s_Box[1], s_Z, s_Step, l_First - 1,
					table.concat(s_T.Row, ',', l_First, math.min(#s_T.Row, l_First + 99))))
			end
			s_T.Row = {}
			s_T.I = 0; s_T.J = s_T.J + 1
			if s_Box[2] + s_T.J * s_Step > s_Box[4] then s_T.Box = s_T.Box + 1; s_T.J = 0 end
		else
			s_T.I = s_T.I + 1
			s_T.Cells = s_T.Cells + 1
			local s_Height = ''
			local s_From = 400.0
			for _ = 1, 8 do
				local s_Ok, s_Hits = pcall(function() return RaycastManager:CollisionRaycast(Vec3(s_X, s_From, s_Z), Vec3(s_X, 50.0, s_Z), 1, 0, s_Flags) end)
				if not s_Ok or s_Hits == nil or #s_Hits == 0 or s_Hits[1].position == nil then break end
				if isTerrain(s_Hits[1]) then s_Height = string.format('%.2f', s_Hits[1].position.y); break end
				s_From = s_Hits[1].position.y - 0.3
			end
			s_T.Row[#s_T.Row + 1] = s_Height
		end
	end
	return false
end

-- ─── ground truth for the bake (Registry.BOT.NAV_GROUND_DUMP) ─────────────────
local GROUND_DUMP_STEP = 4.0
local GROUND_DUMP_PER_CALL = 200
local GROUND_DUMP_PER_LINE = 120

---One budgeted step of the ground dump: per grid cell, a ray down from 400 m. The first surface is logged with
---its kind (T terrain, S static, G group, B breakable, D dynamic, ? other); when it is not terrain, rays continue
---from 0.3 m under it (up to 6 times) until the terrain answers, and that height is logged as well:
---'x,z,kind,y[,terrainY]'. Bounds: the vehicle and walk meshes' extent.
---@return boolean done
function NavZones:_GroundDumpStep()
	if self._GroundDumpDone then return true end
	local s_Dump = self._GroundDump
	if s_Dump == nil then
		local s_X0, s_Z0, s_X1, s_Z1 = math.huge, math.huge, -math.huge, -math.huge
		for _, l_Mesh in ipairs({ self._Mesh, self._VehicleMesh }) do
			for _, l_P in ipairs(l_Mesh and l_Mesh.Points or {}) do
				s_X0, s_Z0 = math.min(s_X0, l_P.X), math.min(s_Z0, l_P.Z)
				s_X1, s_Z1 = math.max(s_X1, l_P.X), math.max(s_Z1, l_P.Z)
			end
		end
		if s_X0 == math.huge then self._GroundDumpDone = true; return true end
		s_Dump = { X0 = math.floor(s_X0 / GROUND_DUMP_STEP) * GROUND_DUMP_STEP, Z0 = math.floor(s_Z0 / GROUND_DUMP_STEP) * GROUND_DUMP_STEP,
			X1 = s_X1, Z1 = s_Z1, I = 0, J = 0, Line = {}, Cells = 0, Since = Utilities:GetTime(), Objects = {} }
		self._GroundDump = s_Dump
		m_CheckLogger:Write(string.format('ground truth: grid %.0f m from (%.0f,%.0f) to (%.0f,%.0f)', GROUND_DUMP_STEP, s_Dump.X0, s_Dump.Z0, s_Dump.X1, s_Dump.Z1))
	end
	local s_Flags = RayCastFlags.DontCheckWater | RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll
	local function kind(p_Hit)
		local s_Ok, s_Name = pcall(function() return p_Hit.rigidBody and p_Hit.rigidBody.typeInfo.name or 'Terrain' end)
		s_Name = s_Ok and tostring(s_Name) or '?'
		return (s_Name:find('Terrain') and 'T') or (s_Name:find('Static') and 'S') or (s_Name:find('Group') and 'G')
			or (s_Name:find('Breakable') and 'B') or (s_Name:find('Dynamic') and 'D') or '?'
	end
	for _ = 1, GROUND_DUMP_PER_CALL do
		local s_X = s_Dump.X0 + s_Dump.I * GROUND_DUMP_STEP
		local s_Z = s_Dump.Z0 + s_Dump.J * GROUND_DUMP_STEP
		if s_Z > s_Dump.Z1 then
			if #s_Dump.Line > 0 then m_CheckLogger:Write('ground truth: ' .. table.concat(s_Dump.Line, ' ')) end
			local s_List = {}
			for l_Key, l_Seen in pairs(s_Dump.Objects) do s_List[#s_List + 1] = { Key = l_Key, Seen = l_Seen } end
			table.sort(s_List, function(p_A, p_B) return p_A.Seen.Count > p_B.Seen.Count end)
			for _, l_Item in ipairs(s_List) do
				m_CheckLogger:Write(string.format('ground truth object: %s cells %d first at (%.0f,%.1f,%.0f)', l_Item.Key, l_Item.Seen.Count, l_Item.Seen.X, l_Item.Seen.Y, l_Item.Seen.Z))
			end
			-- physics bodies do not name their owner, the spatial entities do: which ones' boxes hold these points
			-- (on XP1_001: the US vehicle park's pad, hit as StaticPhysicsEntity at 164.5 over terrain at 158-161)
			self:_GroundOwners({ Vec3(250, 164.5, 388), Vec3(244, 164.5, 372), Vec3(256, 164.5, 404), Vec3(272, 170.3, 376) })
			m_CheckLogger:Write(string.format('ground truth done: %d cells, %d objects, %.1f s', s_Dump.Cells, #s_List, Utilities:GetTime() - s_Dump.Since))
			self._GroundDumpDone = true
			return true
		end
		if s_X > s_Dump.X1 then
			s_Dump.I = 0; s_Dump.J = s_Dump.J + 1
		else
			s_Dump.I = s_Dump.I + 1
			s_Dump.Cells = s_Dump.Cells + 1
			local s_Ok, s_Hits = pcall(function() return RaycastManager:CollisionRaycast(Vec3(s_X, 400.0, s_Z), Vec3(s_X, 50.0, s_Z), 1, 0, s_Flags) end)
			if s_Ok and s_Hits ~= nil and #s_Hits > 0 and s_Hits[1].position ~= nil then
				local s_Kind, s_Y = kind(s_Hits[1]), s_Hits[1].position.y
				if s_Kind ~= 'T' then
					-- which object it is: the hit body's data container, resolved offline against the guid dictionary
					-- (the US vehicle park on XP1_001 is a static pad no offline source carries)
					-- a physics body has no data of its own; try the handles VEXT offers in turn and name which one answered
					local function describe(p_Data, p_Via)
						if p_Data == nil then return nil end
						return string.format('%s %s %s %s', p_Via, p_Data.typeInfo.name, tostring(p_Data.instanceGuid), tostring(p_Data.partitionGuid))
					end
					local s_Body = s_Hits[1].rigidBody
					local s_Key = nil
					for _, l_Try in ipairs({
						function() return describe(Entity(s_Body).data, 'entity') end,
						function() return describe(s_Body.bus.data, 'bus') end,
						function() return describe(s_Body.bus.parentRepresentative, 'busParent') end,
						function() return describe(s_Body.bus.parent and s_Body.bus.parent.data, 'parentBus') end,
					}) do
						local s_Ok3, s_Text = pcall(l_Try)
						if s_Ok3 and s_Text ~= nil then s_Key = s_Text; break end
					end
					s_Key = s_Key or ('unnamed ' .. tostring(s_Body and s_Body.typeInfo and s_Body.typeInfo.name))
					local s_Seen = s_Dump.Objects[s_Key]
					if s_Seen == nil then
						s_Seen = { Count = 0, X = s_X, Y = s_Y, Z = s_Z }
						s_Dump.Objects[s_Key] = s_Seen
					end
					s_Seen.Count = s_Seen.Count + 1
				end
				local s_Entry = string.format('%.0f,%.0f,%s,%.2f', s_X, s_Z, s_Kind, s_Y)
				if s_Kind ~= 'T' then
					local s_From = s_Y - 0.3
					for _ = 1, 6 do
						local s_Ok2, s_Hits2 = pcall(function() return RaycastManager:CollisionRaycast(Vec3(s_X, s_From, s_Z), Vec3(s_X, 50.0, s_Z), 1, 0, s_Flags) end)
						if not s_Ok2 or s_Hits2 == nil or #s_Hits2 == 0 or s_Hits2[1].position == nil then break end
						if kind(s_Hits2[1]) == 'T' then s_Entry = s_Entry .. string.format(',%.2f', s_Hits2[1].position.y); break end
						s_From = s_Hits2[1].position.y - 0.3
					end
				end
				s_Dump.Line[#s_Dump.Line + 1] = s_Entry
				if #s_Dump.Line >= GROUND_DUMP_PER_LINE then
					m_CheckLogger:Write('ground truth: ' .. table.concat(s_Dump.Line, ' '))
					s_Dump.Line = {}
				end
			end
		end
	end
	return false
end

---Logs every spatial entity whose world box holds one of the points (1 m margin): type, data, mesh. Tries the
---entity type names VEXT knows for static geometry and logs how many each iterator yields.
function NavZones:_GroundOwners(p_Points)
	for _, l_Type in ipairs({ 'StaticModelEntity', 'ServerStaticModelEntity', 'StaticModelGroupEntity', 'ServerStaticModelGroupEntity',
		'ClientStaticModelEntity', 'SpatialEntity', 'GameObjectEntity', 'ServerGameObjectEntity' }) do
		local s_Count, s_Found = 0, 0
		local s_Ok, s_Error = pcall(function()
			local s_Iterator = EntityManager:GetIterator(l_Type)
			local s_Entity = s_Iterator:Next()
			while s_Entity ~= nil do
				s_Count = s_Count + 1
				-- by position as well: the boxes did not answer (attempt with 8557 static models, 0 holding a point)
				local s_OkPos, s_Pos = pcall(function() return SpatialEntity(s_Entity).transform.trans end)
				if s_OkPos and s_Pos ~= nil and l_Type == 'ServerStaticModelEntity' and math.sqrt((s_Pos.x - 260) ^ 2 + (s_Pos.z - 385) ^ 2) < 80 then
					local s_OkD, s_Text = pcall(function()
						local s_Data = s_Entity.data
						local s_Mesh = ''
						pcall(function() s_Mesh = ' mesh ' .. tostring(StaticModelEntityData(s_Data).mesh.name) end)
						local s_Part = '?'
						pcall(function() s_Part = tostring(s_Data.partition.name) .. ' ' .. tostring(s_Data.partition.guid) end)
						-- the placing layer: up the entity bus, each level's representative (a ReferenceObjectData in the
						-- partition that placed the blueprint) and its partition name
						local s_Chain = {}
						pcall(function()
							local s_Bus = s_Entity.bus
							for _ = 1, 6 do
								if s_Bus == nil then break end
								local s_Rep = s_Bus.parentRepresentative
								if s_Rep ~= nil then
									local s_RepText = tostring(s_Rep.typeInfo.name)
									pcall(function() s_RepText = s_RepText .. '@' .. tostring(s_Rep.partition.name) end)
									s_Chain[#s_Chain + 1] = s_RepText
								end
								s_Bus = s_Bus.parent
							end
						end)
						s_Part = s_Part .. ' via ' .. (#s_Chain > 0 and table.concat(s_Chain, ' < ') or 'none')
						return string.format('%s %s partition %s%s', s_Data.typeInfo.name, tostring(s_Data.instanceGuid), s_Part, s_Mesh)
					end)
					m_CheckLogger:Write(string.format('ground owner near the US park: at (%.1f,%.1f,%.1f): %s', s_Pos.x, s_Pos.y, s_Pos.z, s_OkD and s_Text or ('? ' .. tostring(s_Text))))
				end
				local s_OkBox, s_Box = pcall(function() return SpatialEntity(s_Entity).transformedAABB end)
				if not s_OkBox and s_Count == 1 then m_CheckLogger:Write('ground owner: no box on ' .. l_Type .. ': ' .. tostring(s_Box)) end
				if s_OkBox and s_Box ~= nil then
					for _, l_P in ipairs(p_Points) do
						if l_P.x >= s_Box.min.x - 1 and l_P.x <= s_Box.max.x + 1 and l_P.y >= s_Box.min.y - 1 and l_P.y <= s_Box.max.y + 1
							and l_P.z >= s_Box.min.z - 1 and l_P.z <= s_Box.max.z + 1 then
							s_Found = s_Found + 1
							local s_OkD, s_Text = pcall(function()
								local s_Data = s_Entity.data
								local s_Mesh = ''
								pcall(function() s_Mesh = ' mesh ' .. tostring(StaticModelEntityData(s_Data).mesh.name) end)
								return string.format('%s %s %s%s', s_Data.typeInfo.name, tostring(s_Data.instanceGuid), tostring(s_Data.partitionGuid), s_Mesh)
							end)
							m_CheckLogger:Write(string.format('ground owner: (%.0f,%.1f,%.0f) in %s box (%.0f,%.1f,%.0f)-(%.0f,%.1f,%.0f): %s', l_P.x, l_P.y, l_P.z, l_Type,
								s_Box.min.x, s_Box.min.y, s_Box.min.z, s_Box.max.x, s_Box.max.y, s_Box.max.z, s_OkD and s_Text or ('? ' .. tostring(s_Text))))
							break
						end
					end
				end
				s_Entity = s_Iterator:Next()
			end
		end)
		m_CheckLogger:Write(string.format('ground owner: iterator %s: %d entities, %d holding a point%s', l_Type, s_Count, s_Found, s_Ok and '' or (' (' .. tostring(s_Error) .. ')')))
	end
end

---One budgeted step of the verification; true when done.
function NavZones:_VerifyStep()
	if self._VerifyDone then return true end
	local s_Flags = RayCastFlags.DontCheckWater | RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll
	local s_V = self._Verify
	if s_V == nil then
		s_V = { Stage = 'walk', Index = 1, Since = Utilities:GetTime(), Off = { walk = 0, vehicle = 0 }, Probed = { walk = 0, vehicle = 0 },
			Worst = { walk = {}, vehicle = {} }, Blocked = 0, Edges = nil, Kinds = {}, Dump = {} }
		self._Verify = s_V
	end
	local s_Budget = VERIFY_PER_CALL
	while s_Budget > 0 do
		if s_V.Stage == 'walk' or s_V.Stage == 'vehicle' then
			local s_Mesh = s_V.Stage == 'walk' and self._Mesh or self._VehicleMesh
			local s_P = s_Mesh and s_Mesh.Points[s_V.Index] or nil
			if s_P == nil then
				s_V.Stage = s_V.Stage == 'walk' and 'cover' or 'edges'
				s_V.Index = 1
			else
				s_Budget = s_Budget - 1
				s_V.Index = s_V.Index + 1
				-- floating: the ground under the point (from just above it) lies more than the tolerance below;
				-- buried: from 10 m above, the first surface is TERRAIN more than the tolerance above the point (a
				-- roof over an indoor point is not terrain). The US park's mesh on XP1_001 was baked 7 m under its pad.
				local s_Dy = nil
				local s_Ok, s_Hits = pcall(function()
					return RaycastManager:CollisionRaycast(Vec3(s_P.X, s_P.Y + 0.5, s_P.Z), Vec3(s_P.X, s_P.Y - 10.0, s_P.Z), 1, 0, s_Flags)
				end)
				if s_Ok and s_Hits ~= nil and #s_Hits > 0 and s_Hits[1].position ~= nil then s_Dy = s_Hits[1].position.y - s_P.Y end
				local s_OkUp, s_Above = pcall(function()
					return RaycastManager:CollisionRaycast(Vec3(s_P.X, s_P.Y + 10.0, s_P.Z), Vec3(s_P.X, s_P.Y + 0.5, s_P.Z), 1, 0, s_Flags)
				end)
				local s_IsTerrain = s_OkUp and s_Above ~= nil and #s_Above > 0 and s_Above[1].position ~= nil
					and (s_Above[1].rigidBody == nil or select(2, pcall(function() return s_Above[1].rigidBody.typeInfo.name:find('Terrain') ~= nil end)) == true)
				if s_IsTerrain then
					s_Dy = s_Above[1].position.y - s_P.Y
				end
				if s_Dy ~= nil then
					local s_Stage = s_V.Stage
					s_V.Probed[s_Stage] = s_V.Probed[s_Stage] + 1
					if math.abs(s_Dy) > VERIFY_HEIGHT_TOLERANCE then
						s_V.Off[s_Stage] = s_V.Off[s_Stage] + 1
						local s_W = s_V.Worst[s_Stage]
						if #s_W < VERIFY_REPORT_LINES then
							-- what is (not) under it: the down hit's body kind, the same ray from 1.5 and 3 m above, the time
							-- (a destroyed house's floor is gone late in a round; an intact level is what the bake describes)
							local function down(p_From)
								local s_Ok2, s_H = pcall(function()
									return RaycastManager:CollisionRaycast(Vec3(s_P.X, s_P.Y + p_From, s_P.Z), Vec3(s_P.X, s_P.Y - 10.0, s_P.Z), 1, 0, s_Flags)
								end)
								if not (s_Ok2 and s_H ~= nil and #s_H > 0 and s_H[1].position ~= nil) then return 'none' end
								local s_NOk, s_Name = pcall(function() return s_H[1].rigidBody and s_H[1].rigidBody.typeInfo.name or 'Terrain' end)
								s_Name = s_NOk and tostring(s_Name) or '?'
								local s_Kind = (s_Name:find('Terrain') and 'T') or (s_Name:find('Static') and 'S') or (s_Name:find('Group') and 'G')
									or (s_Name:find('Breakable') and 'B') or (s_Name:find('Dynamic') and 'D') or '?'
								return string.format('%s%+.1f', s_Kind, s_H[1].position.y - s_P.Y)
							end
							s_Budget = s_Budget - 3
							s_W[#s_W + 1] = string.format('(%.0f,%.0f,%.0f)%+.1f[f%d %s %s %s t%.0f]', s_P.X, s_P.Y, s_P.Z, s_Dy, s_P.Flags or 0,
								down(0.5), down(1.5), down(3.0), Utilities:GetTime())
						end
					end
				end
			end
		elseif s_V.Stage == 'cover' then
			-- the bake's directional cover against the engine, with the bake's own reaches (rm14+): HIGH = a face at
			-- 1.4 m within COVER_HIT; LOW = a face at 0.5 m within COVER_HIT and none at 1.7 m within COVER_CLEAR.
			-- Masked directions are checked on every point (wrongly marked); unmasked ones on every COVER_SAMPLE-th
			-- point (missed: the engine has HIGH cover the bake did not mark).
			local s_P = self._Mesh and self._Mesh.Points[s_V.Index] or nil
			if s_P == nil then
				s_V.Stage = 'vehicle'
				s_V.Index = 1
			else
				local s_Sampled = s_V.Index % COVER_SAMPLE == 0
				s_V.Index = s_V.Index + 1
				s_V.CoverAgree = s_V.CoverAgree or 0
				s_V.CoverWrong = s_V.CoverWrong or 0
				s_V.CoverMissed = s_V.CoverMissed or 0
				s_V.CoverSampled = s_V.CoverSampled or 0
				s_V.CoverFirst = s_V.CoverFirst or {}
				s_V.MissedFirst = s_V.MissedFirst or {}
				for l_Bit = 0, 7 do
					local s_High = ((s_P.CoverHigh or 0) & (1 << l_Bit)) ~= 0
					local s_Low = ((s_P.CoverLow or 0) & (1 << l_Bit)) ~= 0
					local s_D = COVER_DIRS[l_Bit + 1]
					-- the hit: nil, or its body kind letter and distance ('S1.2'), so a disagreement names what the engine has
					local function face(p_H, p_Reach)
						s_Budget = s_Budget - 1
						local s_Ok, s_Hits = pcall(function()
							return RaycastManager:CollisionRaycast(Vec3(s_P.X, s_P.Y + p_H, s_P.Z), Vec3(s_P.X + s_D[1] * p_Reach, s_P.Y + p_H, s_P.Z + s_D[2] * p_Reach), 1, 0, s_Flags)
						end)
						if not (s_Ok and s_Hits ~= nil and #s_Hits > 0) then return nil end
						local s_Hit = s_Hits[1]
						local s_NOk, s_Name = pcall(function() return s_Hit.rigidBody and s_Hit.rigidBody.typeInfo.name or 'Terrain' end)
						s_Name = s_NOk and tostring(s_Name) or '?'
						local s_Kind = (s_Name:find('Terrain') and 'T') or (s_Name:find('Static') and 'S') or (s_Name:find('Group') and 'G')
							or (s_Name:find('Breakable') and 'B') or (s_Name:find('Dynamic') and 'D') or '?'
						local s_Dist = s_Hit.position and math.sqrt((s_Hit.position.x - s_P.X) ^ 2 + (s_Hit.position.z - s_P.Z) ^ 2) or -1
						return string.format('%s%.1f', s_Kind, s_Dist)
					end
					if s_High or s_Low then
						local s_Why
						if s_High then
							s_Why = face(1.4, COVER_HIT) == nil and 'none' or nil
						else
							local s_Top = face(1.7, COVER_CLEAR)
							s_Why = face(0.5, COVER_HIT) == nil and 'none' or (s_Top and ('top' .. s_Top) or nil)
						end
						if s_Why == nil then s_V.CoverAgree = s_V.CoverAgree + 1 else
							s_V.CoverWrong = s_V.CoverWrong + 1
							if #s_V.CoverFirst < VERIFY_REPORT_LINES and s_Low and s_Why == 'none' then
								-- does the engine's sideways ray miss a shallow slope? the ground 1.3 m out (down from 10 m
								-- above) against the ray height, and the 0.5 m ray again from 0.3 m higher
								local s_GX, s_GZ = s_P.X + s_D[1] * 1.3, s_P.Z + s_D[2] * 1.3
								local s_GOk, s_GHits = pcall(function()
									return RaycastManager:CollisionRaycast(Vec3(s_GX, s_P.Y + 10.0, s_GZ), Vec3(s_GX, s_P.Y - 10.0, s_GZ), 1, 0, s_Flags)
								end)
								local s_GY = (s_GOk and s_GHits ~= nil and #s_GHits > 0 and s_GHits[1].position) and (s_GHits[1].position.y - s_P.Y) or nil
								s_Budget = s_Budget - 1
								s_Why = string.format('none,g1.3%s,h0.8%s', s_GY and string.format('%+.2f', s_GY) or '?', face(0.8, COVER_HIT) or '-')
							end
							if #s_V.CoverFirst < VERIFY_REPORT_LINES then
								s_V.CoverFirst[#s_V.CoverFirst + 1] = string.format('(%.0f,%.0f,%.0f)b%d%s:%s', s_P.X, s_P.Y, s_P.Z, l_Bit, s_High and 'H' or 'L', s_Why)
							end
						end
					elseif s_Sampled then
						s_V.CoverSampled = s_V.CoverSampled + 1
						local s_Hit = face(1.4, COVER_MISS)
						if s_Hit ~= nil then
							s_V.CoverMissed = s_V.CoverMissed + 1
							s_V.MissedKinds = s_V.MissedKinds or {}
							s_V.MissedKinds[s_Hit:sub(1, 1)] = (s_V.MissedKinds[s_Hit:sub(1, 1)] or 0) + 1
							if #s_V.MissedFirst < VERIFY_REPORT_LINES then
								s_V.MissedFirst[#s_V.MissedFirst + 1] = string.format('(%.0f,%.0f,%.0f)b%d:%s', s_P.X, s_P.Y, s_P.Z, l_Bit, s_Hit)
							end
						end
					end
				end
			end
		elseif s_V.Stage == 'edges' then
			local s_Mesh = self._VehicleMesh
			if s_V.Edges == nil then
				s_V.Edges = {}
				for l_A = 1, s_Mesh and #s_Mesh.Points or 0 do
					for _, l_Edge in ipairs(s_Mesh.Neighbours[l_A] or {}) do
						if l_A < l_Edge.To then s_V.Edges[#s_V.Edges + 1] = { A = l_A, B = l_Edge.To, Edge = l_Edge } end
					end
				end
			end
			local s_Item = s_V.Edges[s_V.Index]
			if s_Item == nil then
				s_V.Stage = 'report'
			else
				s_V.Index = s_V.Index + 1
				local s_A, s_B = s_Mesh.Points[s_Item.A], s_Mesh.Points[s_Item.B]
				local s_Chain = { Vec3(s_A.X, s_A.Y, s_A.Z) }
				for _, l_Corner in ipairs(s_Item.Edge.Corners or {}) do s_Chain[#s_Chain + 1] = l_Corner end
				s_Chain[#s_Chain + 1] = Vec3(s_B.X, s_B.Y, s_B.Z)
				local s_Kind, s_Where, s_Centre, s_Rays = _EdgeHit(s_Chain, VEHICLE_HALF_WIDTH, s_Flags)
				s_Budget = s_Budget - math.max(1, s_Rays)
				if s_Kind ~= nil then
					s_V.Blocked = s_V.Blocked + 1
					s_V.Kinds[s_Kind] = (s_V.Kinds[s_Kind] or 0) + 1
					s_V.Dump[#s_V.Dump + 1] = string.format('%.0f,%.0f,%s%s%.1f', (s_A.X + s_B.X) / 2, (s_A.Z + s_B.Z) / 2,
						s_Kind:sub(1, 1), s_Centre and 'c' or 'f', s_Where and (s_Where.y - s_A.Y) or 0)
				end
			end
		else
			for _, l_Stage in ipairs({ 'walk', 'vehicle' }) do
				m_CheckLogger:Write(string.format('nav verify %s heights: %d of %d points more than %.1f m off the engine ground; first: %s', l_Stage,
					s_V.Off[l_Stage], s_V.Probed[l_Stage], VERIFY_HEIGHT_TOLERANCE, table.concat(s_V.Worst[l_Stage], ' ')))
			end
			m_CheckLogger:Write(string.format('nav verify cover directions: %d agree, %d disagree with the engine; first: %s',
				s_V.CoverAgree or 0, s_V.CoverWrong or 0, table.concat(s_V.CoverFirst or {}, ' ')))
			local s_MK = {}
			for l_K, l_N in pairs(s_V.MissedKinds or {}) do s_MK[#s_MK + 1] = l_K .. ' ' .. l_N end
			table.sort(s_MK)
			m_CheckLogger:Write(string.format('nav verify cover missed: %d of %d sampled unmasked directions have HIGH cover in the engine (by body: %s); first: %s',
				s_V.CoverMissed or 0, s_V.CoverSampled or 0, table.concat(s_MK, ', '), table.concat(s_V.MissedFirst or {}, ' ')))
			local s_KindList = {}
			for l_Kind, l_Count in pairs(s_V.Kinds) do s_KindList[#s_KindList + 1] = l_Kind .. ' ' .. l_Count end
			table.sort(s_KindList)
			m_CheckLogger:Write(string.format('nav verify vehicle edges: %d of %d meet a static face within %.1f m of the line at 0.5 or 1.5 m (%s), %.1f s',
				s_V.Blocked, s_V.Edges and #s_V.Edges or 0, VEHICLE_HALF_WIDTH, table.concat(s_KindList, ', '), Utilities:GetTime() - s_V.Since))
			for l_First = 1, #s_V.Dump, 80 do
				m_CheckLogger:Write('nav verify blocked edges: ' .. table.concat(s_V.Dump, ' ', l_First, math.min(#s_V.Dump, l_First + 79)))
			end
			self._VerifyDone = true
			return true
		end
	end
	return false
end

---Called every pre-update until it reports done: the ground dump and wall scan when NAV_GROUND_DUMP is on,
---then the verification. Nothing here changes a mesh.
function NavZones:VehicleCheckStep()
	local s_Dump = Registry ~= nil and Registry.BOT.NAV_GROUND_DUMP
	if s_Dump and not self._TerrainDumpDone then
		self:_TerrainDumpStep()
		return false
	end
	if s_Dump and not self._GroundDumpDone then
		self:_GroundDumpStep()
		return false
	end
	if not self:_VerifyStep() then return false end
	if s_Dump and self._WallScan == nil and not self._WallScanStarted then
		self._WallScanStarted = true
		local s_LevelOk, s_Level = pcall(function() return SharedUtils:GetLevelName() or '' end)
		for l_Name, l_Boxes in pairs(VEHICLE_WALL_SCAN) do
			if s_LevelOk and s_Level:find(l_Name, 1, true) then
				self._WallScan = { Boxes = l_Boxes, Box = 1, I = 0, J = 0, Hits = {}, Count = 0, Cells = 0, Since = Utilities:GetTime() }
			end
		end
	end
	return self:_WallScanStep()
end

---One budgeted step of the wall scan (see VEHICLE_WALL_SCAN); true when there is nothing (left) to scan.
function NavZones:_WallScanStep()
	local s_Scan = self._WallScan
	if s_Scan == nil or s_Scan.Done then return true end
	local s_Flags = RayCastFlags.DontCheckWater | RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll
	local s_Budget = VEHICLE_WALL_SCAN_PER_CALL
	while s_Budget > 0 do
		local s_Box = s_Scan.Boxes[s_Scan.Box]
		if s_Box == nil then
			if #s_Scan.Hits > 0 then m_CheckLogger:Write('vehicle wall scan: ' .. table.concat(s_Scan.Hits, ' ')) end
			m_CheckLogger:Write(string.format('vehicle wall scan done: %d boxes, %d cells, %d hits, %.1f s', #s_Scan.Boxes, s_Scan.Cells, s_Scan.Count, Utilities:GetTime() - s_Scan.Since))
			s_Scan.Done = true
			return true
		end
		local s_X = s_Box[1] + s_Scan.I * VEHICLE_WALL_SCAN_STEP
		local s_Z = s_Box[2] + s_Scan.J * VEHICLE_WALL_SCAN_STEP
		if s_X > s_Box[3] then
			s_Scan.I = 0; s_Scan.J = s_Scan.J + 1
		elseif s_Z > s_Box[4] then
			s_Scan.Box = s_Scan.Box + 1; s_Scan.I = 0; s_Scan.J = 0
		else
			s_Scan.I = s_Scan.I + 1
			s_Scan.Cells = s_Scan.Cells + 1
			s_Budget = s_Budget - 1
			pcall(function()
				local s_Down = RaycastManager:CollisionRaycast(Vec3(s_X, s_Box[5] + 8.0, s_Z), Vec3(s_X, s_Box[5] - 8.0, s_Z), 1, 0, s_Flags)
				if s_Down == nil or #s_Down == 0 or s_Down[1].position == nil then return end
				-- both ray heights the edge check uses; a hit only at 1.5 m (h) is something the 0.5 m ray passes under
				-- (the wagons on XP1_001's railway at the highway-to-city crossing)
				for _, l_Height in ipairs(VEHICLE_RAY_HEIGHTS) do
				local s_Y = s_Down[1].position.y + l_Height
				for _, l_Dir in ipairs({ { VEHICLE_WALL_SCAN_STEP, 0 }, { 0, VEHICLE_WALL_SCAN_STEP } }) do
					local s_Hits = RaycastManager:CollisionRaycast(Vec3(s_X, s_Y, s_Z), Vec3(s_X + l_Dir[1], s_Y, s_Z + l_Dir[2]), 1, 0, s_Flags)
					local s_Kind, s_Where = _StaticWallHit(s_Hits)
					if s_Kind ~= nil and s_Where ~= nil then
						s_Scan.Count = s_Scan.Count + 1
						s_Scan.Hits[#s_Scan.Hits + 1] = string.format('%.1f,%.1f%s', s_Where.x, s_Where.z, l_Height > VEHICLE_RAY_HEIGHT and ',h' or '')
						if #s_Scan.Hits >= 80 then
							m_CheckLogger:Write('vehicle wall scan: ' .. table.concat(s_Scan.Hits, ' '))
							s_Scan.Hits = {}
						end
					end
				end
				end
			end)
		end
	end
	return false
end

---The class bit of a vehicle on the vehicle mesh: its blueprint (the partition holding its VehicleEntityData)
---named in the bake's classes. 0 when the mesh has classes but this vehicle is in none (masked edges stay closed
---to it), nil when the mesh has no classes (no masks either).
---@return integer|nil
function NavZones:VehicleClassBit(p_Mesh, p_Controllable)
	if p_Mesh == nil or p_Mesh.Classes == nil then return nil end
	local s_Ok, s_Name = pcall(function() return string.lower(tostring(p_Controllable.data.partition.name)) end)
	if not s_Ok then return 0 end
	for _, l_Class in ipairs(p_Mesh.Classes) do
		for _, l_Vehicle in ipairs(l_Class.vehicles or {}) do
			if string.lower(l_Vehicle) == s_Name then return math.floor(l_Class.bit) end
		end
	end
	return 0
end

---Connected parts of a mesh for one vehicle class (edges masked against the class do not connect); cached per
---class until the mesh changes. nil class = the mesh's own parts.
---@return table<integer, integer> point -> part
function NavZones:ClassParts(p_Mesh, p_ClassBit)
	if p_ClassBit == nil then return p_Mesh.Part end
	p_Mesh.ClassParts = p_Mesh.ClassParts or {}
	local s_Cached = p_Mesh.ClassParts[p_ClassBit]
	if s_Cached ~= nil and s_Cached.Topology == self._Topology then return s_Cached.Part end
	local s_Part, s_Count = {}, 0
	for l_Start = 1, #p_Mesh.Points do
		if s_Part[l_Start] == nil then
			s_Count = s_Count + 1
			s_Part[l_Start] = s_Count
			local s_Stack = { l_Start }
			while #s_Stack > 0 do
				local s_Current = table.remove(s_Stack)
				for _, l_Edge in ipairs(p_Mesh.Neighbours[s_Current]) do
					if s_Part[l_Edge.To] == nil and not l_Edge.Removed and (l_Edge.Mask == nil or (l_Edge.Mask & p_ClassBit) ~= 0) then
						s_Part[l_Edge.To] = s_Count
						s_Stack[#s_Stack + 1] = l_Edge.To
					end
				end
			end
		end
	end
	p_Mesh.ClassParts[p_ClassBit] = { Topology = self._Topology, Part = s_Part }
	return s_Part
end


---Is a mesh point covered from a threat? The direction from the point to the threat, in the bake's 8 sectors.
---@param p_Point table a mesh point
---@param p_Threat Vec3
---@param p_Standing boolean true: only HIGH cover counts; false (crouched): LOW or HIGH
---@return boolean
function NavZones:CoveredFrom(p_Point, p_Threat, p_Standing)
	local s_DX, s_DZ = p_Threat.x - p_Point.X, p_Threat.z - p_Point.Z
	if s_DX == 0 and s_DZ == 0 then return false end
	local s_Bit = math.floor(math.atan(s_DZ, s_DX) / (math.pi / 4) + 0.5) % 8
	local s_Mask = p_Standing and (p_Point.CoverHigh or 0) or ((p_Point.CoverLow or 0) | (p_Point.CoverHigh or 0))
	return (s_Mask & (1 << s_Bit)) ~= 0
end

function NavZones:GetVehicleMesh()
	return self._VehicleMesh
end

function NavZones:GetMesh()
	return self._Mesh
end

---The zones the point of the mesh is in (zones overlap).
---@param p_Point integer|nil
---@return NavZone[]
function NavZones:ZonesOf(p_Point)
	return p_Point and self._PointZones[p_Point] or {}
end

---The zone to walk around in at the point: the one of the objective if the point is in it, else the first zone of the
---point (not a hub: only where paths meet, nothing to walk around in), else the mesh.
---@param p_Point integer
---@param p_Objective string|nil
---@return NavZone|nil
function NavZones:ZoneAtPoint(p_Point, p_Objective)
	local s_Zones = self:ZonesOf(p_Point)
	for l_Index = 1, #s_Zones do
		if s_Zones[l_Index].Name == p_Objective then
			return s_Zones[l_Index]
		end
	end
	for l_Index = 1, #s_Zones do
		if s_Zones[l_Index].Kind ~= 'hub' then
			return s_Zones[l_Index]
		end
	end
	return self._Mesh
end

---The junction of the mesh at the waypoint, with the zone it leads into.
---@param p_Waypoint Waypoint
---@return { Zone: NavZone, Junction: NavZoneJunction }|nil
function NavZones:GetJunction(p_Waypoint)
	if self._Mesh == nil or p_Waypoint == nil or p_Waypoint.ID == nil then
		return nil
	end
	local s_Junction = self._Mesh.ByWaypoint[p_Waypoint.ID]
	if s_Junction == nil then
		return nil
	end
	return { Zone = self:ZoneAtPoint(s_Junction.Point, nil), Junction = s_Junction }
end

---The junction of the mesh (of this zone) at the waypoint.
---@param p_Zone NavZone
---@param p_Waypoint Waypoint
---@return NavZoneJunction|nil
function NavZones:GetJunctionIn(p_Zone, p_Waypoint)
	if p_Zone.ByWaypoint == nil or p_Waypoint == nil or p_Waypoint.ID == nil then
		return nil
	end
	return p_Zone.ByWaypoint[p_Waypoint.ID]
end

---The vehicle-network of the zone a land vehicle stands in (a capture point, a base: where vehicles spawn), and its
---point closest to p_Position up to p_Range (horizontal metres) away. The zone of p_Objective first. nil if none.
---@param p_Position Vec3
---@param p_Range number
---@param p_Objective string|nil
---@return NavZone|nil the vehicle-view of the zone
---@return integer|nil
function NavZones:VehicleZoneAt(p_Position, p_Range, p_Objective)
	if self._VehicleMesh == nil then
		return nil, nil
	end
	local s_Point = self:Closest(self._VehicleMesh, p_Position, nil, p_Range)
	if s_Point == nil then
		return nil, nil
	end
	local s_Found = nil
	-- Else the zone closest to it whose network the point is on (a vehicle spawn at the edge of a capture point, the
	-- point not in its area: MP_018 A).
	local s_Near = nil
	local s_NearDistance = math.huge
	local s_Part = self._VehicleMesh.Part[s_Point]
	for _, l_Zone in pairs(self._Zones) do
		if l_Zone.Vehicle ~= nil and l_Zone.Vehicle.InsideSet[s_Point] then
			if l_Zone.Name == p_Objective then
				return l_Zone.Vehicle, s_Point
			end
			s_Found = s_Found or l_Zone.Vehicle
		elseif l_Zone.Vehicle ~= nil and #l_Zone.Vehicle.Inside > 0
			and self._VehicleMesh.Part[l_Zone.Vehicle.Inside[1]] == s_Part then
			local s_Distance = l_Zone.Center:Distance(p_Position)
			if s_Distance < s_NearDistance then
				s_Near = l_Zone.Vehicle
				s_NearDistance = s_Distance
			end
		end
	end
	s_Found = s_Found or s_Near
	if s_Found == nil then
		return nil, nil
	end
	return s_Found, s_Point
end

---The points of the zone's mesh up to about p_Range metres around the position (horizontally; the cells of the grid,
---some are farther away): the searches near a position don't go over all points.
---@param p_Zone NavZone
---@param p_Position Vec3
---@param p_Range number
---@return integer[]
function NavZones:PointsAround(p_Zone, p_Position, p_Range)
	return _PointsAround(p_Zone.Grid, p_Position, p_Range)
end

---@return table<string, NavZone>
function NavZones:GetZones()
	return self._Zones
end

---Scores the points p_Indices (nil: all points of the zone) for Closest, returns the best so far.
---@return integer|nil, boolean, number
local function _ScanClosest(p_Zone, p_Indices, p_Position, p_Avoid, p_RangeSq, p_Best, p_BestOtherFloor, p_BestDistance)
	local s_Points = p_Zone.Points
	local s_Part = p_Zone.Part
	local s_PartSize = p_Zone.PartSize
	local s_X, s_Y, s_Z = p_Position.x, p_Position.y, p_Position.z
	for l_Entry = 1, p_Indices ~= nil and #p_Indices or #s_Points do
		local l_Index = p_Indices ~= nil and p_Indices[l_Entry] or l_Entry
		if l_Index ~= p_Avoid and (s_PartSize[s_Part[l_Index]] or 0) >= MIN_PART then
			local s_Point = s_Points[l_Index]
			local s_DeltaX = s_Point.X - s_X
			local s_DeltaY = s_Point.Y - s_Y
			local s_DeltaZ = s_Point.Z - s_Z
			local s_Horizontal = s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ
			if p_RangeSq == nil or s_Horizontal <= p_RangeSq then
				local s_Distance = s_Horizontal + 4 * s_DeltaY * s_DeltaY
				local s_OtherFloor = math.abs(s_DeltaY) > FLOOR_HEIGHT
				if (p_BestOtherFloor and not s_OtherFloor) or (s_OtherFloor == p_BestOtherFloor and s_Distance < p_BestDistance) then
					p_BestDistance = s_Distance
					p_BestOtherFloor = s_OtherFloor
					p_Best = l_Index
				end
			end
		end
	end
	return p_Best, p_BestOtherFloor, p_BestDistance
end

---The point of the network closest to the position. Points on the same floor (FLOOR_HEIGHT) come first: a soldier
---can't reach the point above it. Not on an island of the mesh (fewer than MIN_PART points, e.g. a point behind a wall
---the checks of the game cut off): the bot can't get there, no route leads on from there.
---Searches the grid ring by ring outwards (the same result as all points, the zones share the whole mesh).
---@param p_Zone NavZone
---@param p_Position Vec3
---@param p_Avoid? integer a point not to take (a dead end the bot got stuck at)
---@param p_Range? number only points up to this many metres away horizontally (nil: any)
---@return integer|nil point, number distance
function NavZones:Closest(p_Zone, p_Position, p_Avoid, p_Range)
	local s_Best = nil
	local s_BestOtherFloor = true
	local s_BestDistance = math.huge
	local s_Grid = p_Zone.Grid
	local s_RangeSq = p_Range ~= nil and p_Range * p_Range or nil
	local s_CellX = math.floor(p_Position.x / GRID_CELL)
	local s_CellZ = math.floor(p_Position.z / GRID_CELL)
	-- Beyond this ring there are no cells with points.
	local s_Extent = math.max(s_CellX - s_Grid.MinX, s_Grid.MaxX - s_CellX, s_CellZ - s_Grid.MinZ, s_Grid.MaxZ - s_CellZ)
	local s_MaxRings = p_Range ~= nil and math.ceil(p_Range / GRID_CELL) or GRID_MAX_RINGS
	local s_Cells = s_Grid.Cells
	for l_Ring = 0, math.min(s_MaxRings, s_Extent) do
		for l_X = -l_Ring, l_Ring do
			-- The rows at the top and bottom of the ring whole, of the others only both ends.
			local s_Step = (l_X == -l_Ring or l_X == l_Ring) and 1 or math.max(2 * l_Ring, 1)
			for l_Z = -l_Ring, l_Ring, s_Step do
				local s_Cell = s_Cells[_CellKey(s_CellX + l_X, s_CellZ + l_Z)]
				if s_Cell ~= nil then
					s_Best, s_BestOtherFloor, s_BestDistance = _ScanClosest(p_Zone, s_Cell, p_Position, p_Avoid, s_RangeSq,
						s_Best, s_BestOtherFloor, s_BestDistance)
				end
			end
		end
		-- The points of the next rings are at least this far away horizontally (and the height only adds).
		if s_Best ~= nil and not s_BestOtherFloor and s_BestDistance <= (l_Ring * GRID_CELL) ^ 2 then
			return s_Best, math.sqrt(s_BestDistance)
		end
	end
	-- Nothing at all close by: all points. Not for a point on the same floor far away while one on another floor is close
	-- (MP_017: bots out of a boat in the water at the beach, the mesh 3 m higher 14 m away; they were sent to a point at
	-- the height of the water 500 m away and stood there).
	if p_Range == nil and s_Extent > s_MaxRings and s_Best == nil then
		s_Best, s_BestOtherFloor, s_BestDistance = _ScanClosest(p_Zone, nil, p_Position, p_Avoid, nil, nil, true, math.huge)
	end
	return s_Best, math.sqrt(s_BestDistance)
end

-- A spawn of the game can lie outside of the mesh (the alternate spawns of a capture point, 70 m from the flag): the
-- closest points may be behind a wall. ZoneAtVisible casts rays to the closest ones, at most this many, at these heights.
local VISIBLE_CANDIDATES = 8
local VISIBLE_HEIGHTS = { 0.5, 1.2 }

---The mesh at the position: a point within p_Range on the same floor the soldier can walk to straight (no wall between,
---rays at knee and chest height), and the zone there (ZoneAtPoint). Used for bots that spawn at the spawn-points of the
---game. nil, nil if there is no such point; the closest point on the floor then as third value.
---@param p_Position Vec3
---@param p_Range number
---@param p_Objective string|nil
---@return NavZone|nil, integer|nil, integer|nil
function NavZones:ZoneAtVisible(p_Position, p_Range, p_Objective)
	if self._Mesh == nil then
		return nil, nil, nil
	end
	local s_Points = self._Mesh.Points
	local s_Part = self._Mesh.Part
	local s_PartSize = self._Mesh.PartSize
	local s_Candidates = {}
	local s_X, s_Y, s_Z = p_Position.x, p_Position.y, p_Position.z
	local s_Around = _PointsAround(self._Mesh.Grid, p_Position, p_Range)
	for l_Entry = 1, #s_Around do
		local l_Index = s_Around[l_Entry]
		local s_Point = s_Points[l_Index]
		local s_DeltaX = s_Point.X - s_X
		local s_DeltaZ = s_Point.Z - s_Z
		local s_Distance = s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ
		-- Not on an island of the mesh (a nook next to a spawn the checks cut off): no way leads on from there.
		if s_Distance <= p_Range * p_Range and math.abs(s_Point.Y - s_Y) <= FLOOR_HEIGHT
			and (s_PartSize[s_Part[l_Index]] or 0) >= MIN_PART then
			s_Candidates[#s_Candidates + 1] = { l_Index, s_Distance }
		end
	end
	if #s_Candidates == 0 then
		return nil, nil, nil
	end
	table.sort(s_Candidates, function(p_A, p_B) return p_A[2] < p_B[2] end)
	local s_Flags = RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll | RayCastFlags.DontCheckWater
	---@cast s_Flags RayCastFlags
	---@type MaterialFlags|integer
	local s_NoMaterialFlags = 0
	for l_Index = 1, math.min(VISIBLE_CANDIDATES, #s_Candidates) do
		local l_Point = s_Candidates[l_Index][1]
		local s_Target = s_Points[l_Point].Position
		local s_Clear = true
		for _, l_Height in ipairs(VISIBLE_HEIGHTS) do
			local s_Up = Vec3(0, l_Height, 0)
			if RaycastManager:CollisionRaycast(p_Position + s_Up, s_Target + s_Up, 1, s_NoMaterialFlags, s_Flags)[1] ~= nil then
				s_Clear = false
				break
			end
		end
		if s_Clear then
			return self:ZoneAtPoint(l_Point, p_Objective), l_Point, s_Candidates[1][1]
		end
	end
	return nil, nil, s_Candidates[1][1]
end

---Whether every connection of the point was given up already (a dead end for the bot standing there).
---@param p_Zone NavZone
---@param p_Point integer
---@return boolean
function NavZones:IsBlockedIn(p_Zone, p_Point)
	local s_Neighbours = p_Zone.Neighbours[p_Point] or {}
	for l_Index = 1, #s_Neighbours do
		if s_Neighbours[l_Index].Penalty <= 0.0 and not s_Neighbours[l_Index].Against then
			return false
		end
	end
	return true
end

---Whether the two points stay connected without the connection between them (it isn't the only way between two parts
---of the mesh).
---@param p_Mesh NavZone
---@param p_A integer
---@param p_B integer
---@return boolean
local function _ConnectedWithout(p_Mesh, p_A, p_B)
	local s_Seen = { [p_A] = true }
	local s_Stack = { p_A }
	while #s_Stack > 0 do
		local s_Current = table.remove(s_Stack)
		local s_Neighbours = p_Mesh.Neighbours[s_Current]
		for l_Index = 1, #s_Neighbours do
			local l_Edge = s_Neighbours[l_Index]
			local s_Next = l_Edge.To
			if not l_Edge.Removed and not s_Seen[s_Next] and not (s_Current == p_A and s_Next == p_B) then
				if s_Next == p_B then
					return true
				end
				s_Seen[s_Next] = true
				s_Stack[#s_Stack + 1] = s_Next
			end
		end
	end
	return false
end

---How many points can be reached from p_Start without the connection p_A - p_B, counted up to p_Limit.
---@param p_Mesh NavZone
---@param p_Start integer
---@param p_A integer
---@param p_B integer
---@param p_Limit integer
---@return integer
local function _SizeWithout(p_Mesh, p_Start, p_A, p_B, p_Limit)
	local s_Seen = { [p_Start] = true }
	local s_Count = 1
	local s_Stack = { p_Start }
	while #s_Stack > 0 and s_Count < p_Limit do
		local s_Current = table.remove(s_Stack)
		local s_Neighbours = p_Mesh.Neighbours[s_Current]
		for l_Index = 1, #s_Neighbours do
			local l_Edge = s_Neighbours[l_Index]
			local s_Next = l_Edge.To
			if not l_Edge.Removed and not s_Seen[s_Next] and not (s_Current == p_A and s_Next == p_B)
				and not (s_Current == p_B and s_Next == p_A) then
				s_Seen[s_Next] = true
				s_Count = s_Count + 1
				s_Stack[#s_Stack + 1] = s_Next
			end
		end
	end
	return s_Count
end

---A bot got stuck between the two points: all bots avoid the connection from now on (until the level ends).
---@param p_Zone NavZone
---@param p_A integer
---@param p_B integer
function NavZones:BlockEdge(p_Zone, p_A, p_B)
	local s_Remove = nil
	for _, l_Pair in ipairs({ { p_A, p_B }, { p_B, p_A } }) do
		local s_Neighbours = p_Zone.Neighbours[l_Pair[1]] or {}
		for l_Index = 1, #s_Neighbours do
			local l_Edge = s_Neighbours[l_Index]
			if l_Edge.To == l_Pair[2] then
				l_Edge.Penalty = l_Edge.Penalty + BLOCKED_PENALTY
				-- Given up too often: no way at all, also not for goals and exits behind it (the parts change). Not
				-- the only way between two parts of the mesh: bots crowding on stairs get stuck as well, and without
				-- it no route would lead on (it stays expensive). Unless it only cuts off a few points (MIN_PART, no
				-- junctions there either): a junction on a ramp the mesh reaches over its side, the bots fell off
				-- and tried again for minutes.
				if not l_Edge.Removed and l_Edge.Penalty >= BLOCKED_PENALTY * REMOVE_AFTER then
					if s_Remove == nil then
						local s_Mesh = p_Zone.Mesh
						s_Remove = _ConnectedWithout(s_Mesh, p_A, p_B)
							or _SizeWithout(s_Mesh, p_A, p_A, p_B, MIN_PART) < MIN_PART
							or _SizeWithout(s_Mesh, p_B, p_A, p_B, MIN_PART) < MIN_PART
					end
					l_Edge.Removed = s_Remove
				end
			end
		end
	end
	self._Penalties = self._Penalties + 1
	local s_Removed = s_Remove == true
	if s_Removed then
		self._Topology = self._Topology + 1
		_ComputeParts(p_Zone.Mesh)
		m_Logger:Write('zone ' .. p_Zone.Name .. ': connection ' .. p_A .. '-' .. p_B .. ' removed')
	end
end

---Whether the connection was given up REMOVE_AFTER times but kept: it is the only way between two parts of the mesh
---(BlockEdge). A bot stuck there again is put across it (Bot:_ZoneGiveUpConnection).
---@param p_Zone NavZone
---@param p_A integer
---@param p_B integer
---@return boolean
function NavZones:IsKeptBlocked(p_Zone, p_A, p_B)
	local s_Neighbours = p_Zone.Neighbours[p_A] or {}
	for l_Index = 1, #s_Neighbours do
		local l_Edge = s_Neighbours[l_Index]
		if l_Edge.To == p_B then
			return not l_Edge.Removed and l_Edge.Penalty >= BLOCKED_PENALTY * REMOVE_AFTER
		end
	end
	return false
end

-- A second death in a damage area this close to an earlier one: a hazard on the mesh (the rails in a metro), not the
-- border of the combat area (those deaths are spread out). The points this close to it are left out until the level ends.
local HAZARD_DEATHS_RANGE = 3.0
local HAZARD_POINT_RANGE = 2.5

---A player died in a damage area (weapon "DamageArea"): at the second death at the same place the mesh there is left
---out (its connections are removed): the census sees the ground, not that it kills.
---@param p_Position Vec3
function NavZones:OnDamageAreaDeath(p_Position)
	local s_Mesh = self._Mesh
	if s_Mesh == nil or p_Position == nil then
		return
	end
	local s_Repeated = false
	for l_Index = 1, #self._HazardDeaths do
		if self._HazardDeaths[l_Index]:Distance(p_Position) <= HAZARD_DEATHS_RANGE then
			s_Repeated = true
			break
		end
	end
	self._HazardDeaths[#self._HazardDeaths + 1] = p_Position:Clone()
	if not s_Repeated then
		return
	end
	local s_Removed = 0
	for l_Point = 1, #s_Mesh.Points do
		local s_Position = s_Mesh.Points[l_Point].Position
		local s_DeltaX = s_Position.x - p_Position.x
		local s_DeltaZ = s_Position.z - p_Position.z
		if s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ <= HAZARD_POINT_RANGE * HAZARD_POINT_RANGE
			and math.abs(s_Position.y - p_Position.y) <= FLOOR_HEIGHT then
			for _, l_Edge in ipairs(s_Mesh.Neighbours[l_Point]) do
				if not l_Edge.Removed then
					l_Edge.Removed = true
					s_Removed = s_Removed + 1
					for _, l_Back in ipairs(s_Mesh.Neighbours[l_Edge.To]) do
						if l_Back.To == l_Point then
							l_Back.Removed = true
						end
					end
				end
			end
		end
	end
	if s_Removed > 0 then
		self._Topology = self._Topology + 1
		_ComputeParts(s_Mesh)
		m_Logger:Write('hazard at ' .. tostring(p_Position) .. ': ' .. s_Removed .. ' connections removed')
	end
end

---A bot put onto the point (Bot:_ZoneForceAcross, TeleportToMesh) died there right after, without a killer: the soldier
---doesn't fit there, the game kills it (XP2_Factory Domination: 22 deaths at one point in 600 s). Nobody is put there
---again until the level ends; walking over it is fine.
---@param p_Point integer
function NavZones:MarkDeadly(p_Point)
	if not self._DeadlyPoints[p_Point] then
		self._DeadlyPoints[p_Point] = true
		m_Logger:Write('point ' .. p_Point .. ': bots put there die, nobody is put there again')
	end
end

---@param p_Point integer|nil
---@return boolean
function NavZones:IsDeadly(p_Point)
	return p_Point ~= nil and self._DeadlyPoints[p_Point] == true
end

-- Where soldiers of a team were killed lately the ways cost the team more (GetDanger): it takes the other staircase, the
-- other street, also a longer one (Subway MCOM 8: all attackers came down over one landing, 150 per round died there,
-- the ways round over paths 34-36 were 3-30 % longer and nobody took them). Each kill adds DANGER_PER_DEATH metres to
-- the points up to DANGER_RANGE around it on its floor (DANGER_FLOOR up or down: stairs), at most DANGER_MAX per point.
-- Half of it is gone after DANGER_HALF_LIFE seconds (in steps of DANGER_DECAY_STEP), below DANGER_MIN it is dropped.
local DANGER_RANGE = 6.0
local DANGER_FLOOR = 2.5
local DANGER_PER_DEATH = 15.0
local DANGER_MAX = 50.0
local DANGER_HALF_LIFE = 60.0
local DANGER_DECAY_STEP = 5.0
local DANGER_MIN = 2.0

---A soldier of the team was killed there by the enemy (on foot): the ways there cost the team more for a while.
---@param p_Team TeamId|integer
---@param p_Position Vec3
function NavZones:OnKilled(p_Team, p_Position)
	local s_Mesh = self._Mesh
	if s_Mesh == nil or p_Position == nil then
		return
	end
	self:_DecayDanger()
	local s_Danger = self._Danger[p_Team]
	if s_Danger == nil then
		s_Danger = {}
		self._Danger[p_Team] = s_Danger
	end
	local s_Around = _PointsAround(s_Mesh.Grid, p_Position, DANGER_RANGE)
	for l_Index = 1, #s_Around do
		local l_Point = s_Around[l_Index]
		local s_Position = s_Mesh.Points[l_Point].Position
		local s_DeltaX = s_Position.x - p_Position.x
		local s_DeltaZ = s_Position.z - p_Position.z
		if s_DeltaX * s_DeltaX + s_DeltaZ * s_DeltaZ <= DANGER_RANGE * DANGER_RANGE
			and math.abs(s_Position.y - p_Position.y) <= DANGER_FLOOR then
			s_Danger[l_Point] = math.min((s_Danger[l_Point] or 0.0) + DANGER_PER_DEATH, DANGER_MAX)
		end
	end
	self._DangerVersion = self._DangerVersion + 1
end

---The metres the ways over each point cost the team more: its soldiers were killed there lately (OnKilled). nil: none.
---@param p_Team TeamId|integer|nil
---@return table<integer, number>|nil
function NavZones:GetDanger(p_Team)
	self:_DecayDanger()
	local s_Danger = p_Team ~= nil and self._Danger[p_Team] or nil
	if s_Danger == nil or next(s_Danger) == nil then
		return nil
	end
	return s_Danger
end

---@return integer
function NavZones:GetDangerVersion()
	return self._DangerVersion
end

---Lets the danger fade (DANGER_HALF_LIFE).
function NavZones:_DecayDanger()
	local s_Now = Utilities:GetTime()
	if self._DangerTime == nil or s_Now < self._DangerTime then
		self._DangerTime = s_Now
		return
	end
	local s_Elapsed = s_Now - self._DangerTime
	if s_Elapsed < DANGER_DECAY_STEP then
		return
	end
	self._DangerTime = s_Now
	local s_Factor = 0.5 ^ (s_Elapsed / DANGER_HALF_LIFE)
	local s_Changed = false
	for _, l_Danger in pairs(self._Danger) do
		for l_Point, l_Metres in pairs(l_Danger) do
			local s_Metres = l_Metres * s_Factor
			l_Danger[l_Point] = s_Metres >= DANGER_MIN and s_Metres or nil
			s_Changed = true
		end
	end
	if s_Changed then
		self._DangerVersion = self._DangerVersion + 1
	end
end

-- Metres of the regions a bot avoids more or less (NavZones:Route with a seed).
local SPREAD_REGION = 30.0

---How much longer the ways in the region of the position seem to the bot (Registry.BOT.NAV_ROUTE_SPREAD): the bots
---take different streets and corridors, not all the shortest one. The same for a life of the bot (p_Seed).
---@param p_Seed number
---@param p_X number
---@param p_Z number
---@return number factor 1 .. 1 + NAV_ROUTE_SPREAD
local function _RegionSpread(p_Seed, p_X, p_Z)
	local s_Hash = math.sin(p_Seed * 12.9898 + math.floor(p_X / SPREAD_REGION) * 78.233
		+ math.floor(p_Z / SPREAD_REGION) * 37.719) * 43758.5453
	return 1.0 + Registry.BOT.NAV_ROUTE_SPREAD * (s_Hash - math.floor(s_Hash))
end

---Shortest way through the network (A*).
---@param p_Zone NavZone
---@param p_From integer
---@param p_To integer
---@param p_Seed? number the bot's: its own way among similar ones (_RegionSpread), nil: the shortest
---@param p_Danger? table<integer, number> metres added per point (GetDanger: where its team was killed lately)
---@return integer[]|nil points from p_From to p_To
---@return number cost of the way (with the spread)
---@param p_ClassBit integer|nil the vehicle class bit (vehicle mesh): masked edges without it are closed
---@param p_EdgeCosts? table<integer, table<integer, number>> metres added per direction of a connection (JamFlow)
function NavZones:Route(p_Zone, p_From, p_To, p_Seed, p_Danger, p_ClassBit, p_EdgeCosts)
	if p_From == p_To then
		return { p_From }, 0.0
	end

	local s_Points = p_Zone.Points
	local s_GoalX, s_GoalY, s_GoalZ = s_Points[p_To].X, s_Points[p_To].Y, s_Points[p_To].Z
	local s_Costs = { [p_From] = 0.0 }
	local s_Came = {}
	local s_Closed = {}
	-- Points by their estimate (the straight way to the goal).
	local s_Heap = m_Heap.New()
	m_Heap.Push(s_Heap, 0.0, p_From)

	while s_Heap.Size > 0 do
		local _, s_Current = m_Heap.Pop(s_Heap)
		if s_Current == p_To then
			-- Back from the goal, then reversed.
			local s_Route = { p_To }
			while s_Came[s_Route[#s_Route]] ~= nil do
				s_Route[#s_Route + 1] = s_Came[s_Route[#s_Route]]
			end
			for l_Index = 1, #s_Route // 2 do
				local s_Other = #s_Route - l_Index + 1
				s_Route[l_Index], s_Route[s_Other] = s_Route[s_Other], s_Route[l_Index]
			end
			return s_Route, s_Costs[p_To]
		end

		if not s_Closed[s_Current] then
			s_Closed[s_Current] = true
			local s_Neighbours = p_Zone.Neighbours[s_Current]
			local s_CurrentCost = s_Costs[s_Current]
			for l_Index = 1, #s_Neighbours do
				local l_Edge = s_Neighbours[l_Index]
				local s_To = l_Edge.To
				if not l_Edge.Removed and not l_Edge.Against and not s_Closed[s_To]
					and (p_ClassBit == nil or l_Edge.Mask == nil or (l_Edge.Mask & p_ClassBit) ~= 0) then
					local s_Point = s_Points[s_To]
					local s_Step = l_Edge.Cost
					if p_Seed ~= nil then
						s_Step = s_Step * _RegionSpread(p_Seed, s_Point.X, s_Point.Z)
					end
					local s_Cost = s_CurrentCost + s_Step + l_Edge.Penalty
					-- a vehicle route through a junction kink (rm24 tightTurns): the bypass instead
					if p_ClassBit ~= nil and p_Zone.TightTurns ~= nil and s_Came[s_Current] ~= nil
						and ((p_Zone.TightTurns[s_Came[s_Current] .. '>' .. s_Current .. '>' .. s_To] or 0) & p_ClassBit) ~= 0 then
						s_Cost = s_Cost + TIGHT_TURN_PENALTY
					end
					if p_ClassBit ~= nil and l_Edge.Squeeze ~= nil and (l_Edge.Squeeze & p_ClassBit) ~= 0 then
						s_Cost = s_Cost + SQUEEZE_COST
					end
					if p_Danger ~= nil then
						s_Cost = s_Cost + (p_Danger[s_To] or 0.0)
					end
					if p_EdgeCosts ~= nil and p_EdgeCosts[s_Current] ~= nil then
						s_Cost = s_Cost + (p_EdgeCosts[s_Current][s_To] or 0.0)
					end
					if s_Cost < (s_Costs[s_To] or math.huge) then
						s_Costs[s_To] = s_Cost
						s_Came[s_To] = s_Current
						local s_DeltaX, s_DeltaY, s_DeltaZ = s_Point.X - s_GoalX, s_Point.Y - s_GoalY, s_Point.Z - s_GoalZ
						m_Heap.Push(s_Heap, s_Cost + math.sqrt(s_DeltaX * s_DeltaX + s_DeltaY * s_DeltaY + s_DeltaZ * s_DeltaZ),
							s_To)
					end
				end
			end
		end
	end

	return nil, math.huge
end

---The points a vehicle of that class gets to from p_From, one-way connections in their direction only: point -> 1. A part
---(ClassParts) can hold points it cannot come back from.
---@param p_Zone NavZone
---@param p_From integer
---@param p_ClassBit integer|nil
---@return table<integer, integer>
function NavZones:Reach(p_Zone, p_From, p_ClassBit)
	local s_Reach, s_Open = { [p_From] = 1 }, { p_From }
	while #s_Open > 0 do
		for _, l_Edge in ipairs(p_Zone.Neighbours[table.remove(s_Open)]) do
			if s_Reach[l_Edge.To] == nil and not l_Edge.Removed and not l_Edge.Against
				and (p_ClassBit == nil or l_Edge.Mask == nil or (l_Edge.Mask & p_ClassBit) ~= 0) then
				s_Reach[l_Edge.To] = 1
				s_Open[#s_Open + 1] = l_Edge.To
			end
		end
	end
	return s_Reach
end

---The connection a route takes from p_A to p_B: the cheapest one that is open to the class in that direction. Two points
---may have several: a way of its own for each class (the bake's edgeMasks), one-way copies.
---@param p_Zone NavZone
---@param p_A integer
---@param p_B integer
---@param p_ClassBit integer|nil
---@return table|nil
function NavZones:_RouteEdge(p_Zone, p_A, p_B, p_ClassBit)
	local s_Best, s_BestCost, s_Any = nil, math.huge, nil
	for _, l_Edge in ipairs(p_Zone.Neighbours[p_A]) do
		if l_Edge.To == p_B then
			s_Any = s_Any or l_Edge
			local s_Cost = l_Edge.Cost + l_Edge.Penalty
				+ ((p_ClassBit ~= nil and l_Edge.Squeeze ~= nil and (l_Edge.Squeeze & p_ClassBit) ~= 0) and SQUEEZE_COST or 0.0)
			if not l_Edge.Removed and not l_Edge.Against and s_Cost < s_BestCost
				and (p_ClassBit == nil or l_Edge.Mask == nil or (l_Edge.Mask & p_ClassBit) ~= 0) then
				s_Best, s_BestCost = l_Edge, s_Cost
			end
		end
	end
	return s_Best or s_Any
end

---The positions to walk along a route: the corners of each connection and the points, without the first point.
---@param p_Zone NavZone
---@param p_Route integer[]
---@param p_ClassBit? integer the vehicle class the route is for (as in Route)
---@return { Position: Vec3, Flags: integer }[]
function NavZones:Positions(p_Zone, p_Route, p_ClassBit)
	local s_Result = {}
	for l_Index = 2, #p_Route do
		local s_To = p_Route[l_Index]
		local s_Edge = self:_RouteEdge(p_Zone, p_Route[l_Index - 1], s_To, p_ClassBit)
		local s_Narrow, s_Tight, s_Clearance = nil, nil, nil
		if s_Edge ~= nil then
			-- little room for this class: it holds the line and slows
			local s_Squeezed = p_ClassBit ~= nil and s_Edge.Squeeze ~= nil and (s_Edge.Squeeze & p_ClassBit) ~= 0
			s_Narrow, s_Tight, s_Clearance = s_Edge.Narrow, s_Edge.Tight or s_Squeezed or nil, s_Edge.Clearance
			for l_Corner = 1, #s_Edge.Corners do
				s_Result[#s_Result + 1] = {
					Position = s_Edge.Corners[l_Corner],
					Flags = (s_Edge.Jumps ~= nil and s_Edge.Jumps[l_Corner]) and NavZoneFlags.Jump or 0,
					Narrow = s_Narrow,
					Tight = s_Tight,
					Clearance = s_Clearance,
				}
			end
		end
		local s_Point = p_Zone.Points[s_To]
		s_Result[#s_Result + 1] = { Position = s_Point.Position, Flags = s_Point.Flags, Point = s_To, Narrow = s_Narrow, Tight = s_Tight, Clearance = s_Clearance }
	end
	return s_Result
end

---A random point in the zone that can be reached from p_From, other than p_From. With p_Cover the ones with more cover
---are taken more often; p_Score adds to that (nil: not that point, unless no try finds another).
---@param p_Zone NavZone
---@param p_From integer|nil
---@param p_Cover boolean
---@param p_Score? fun(p_Point: integer): number|nil
---@return integer|nil
function NavZones:RandomPoint(p_Zone, p_From, p_Cover, p_Score)
	local s_Part = p_From and p_Zone.Part[p_From]
	local s_Candidates = {}
	-- An MCOM: on its floor (the zone reaches to floors far below or above, a long way round).
	local s_Floor = p_Zone.Kind == 'mcom' and p_Zone.Center.y or nil
	for _, l_SameFloor in ipairs(s_Floor and { true, false } or { false }) do
		for l_Index = 1, #p_Zone.Inside do
			local l_Point = p_Zone.Inside[l_Index]
			if (s_Part == nil or p_Zone.Part[l_Point] == s_Part)
				and (not l_SameFloor or math.abs(p_Zone.Points[l_Point].Position.y - s_Floor) <= MCOM_FLOOR) then
				s_Candidates[#s_Candidates + 1] = l_Point
			end
		end
		if #s_Candidates > 0 then
			break
		end
	end
	if #s_Candidates == 0 then
		for l_Index = 1, #p_Zone.Points do
			if s_Part == nil or p_Zone.Part[l_Index] == s_Part then
				s_Candidates[#s_Candidates + 1] = l_Index
			end
		end
	end
	if #s_Candidates == 0 then
		return nil
	end
	local s_Not = p_From

	local s_Best = nil
	local s_BestScore = -1
	-- Best of a few random tries: cover wins when defending.
	local s_Fallback = nil
	for _ = 1, p_Cover and 6 or 1 do
		local s_Index = s_Candidates[MathUtils:GetRandomInt(1, #s_Candidates)]
		---@type number|nil
		local s_Extra = 0.0
		if p_Score ~= nil and s_Index ~= s_Not then
			s_Extra = p_Score(s_Index)
			if s_Extra == nil then
				s_Fallback = s_Fallback or s_Index
			end
		end
		if s_Index ~= s_Not and s_Extra ~= nil then
			local s_Score = (p_Cover and p_Zone.Points[s_Index].Cover or 0) + s_Extra
			if s_Best == nil or s_Score > s_BestScore then
				s_BestScore = s_Score
				s_Best = s_Index
			end
		end
	end
	return s_Best or s_Fallback
end

if g_NavZones == nil then
	---@type NavZones
	g_NavZones = NavZones()
end

return g_NavZones
