---@class NavDynamic
---@overload fun():NavDynamic
NavDynamic = class('NavDynamic')

---@type NavZones
local m_NavZones = require('NavZones')
---@type NavRoutes
local m_NavRoutes = require('NavRoutes')
---@type Logger
local m_Logger = Logger('NavDynamic', Debug.Server.PATH)
---@type Utilities
local m_Utilities = require('__shared/Utilities')

-- The walking mesh follows the level as it is now, not as it was baked: destruction opens walls and drops
-- rubble, and no server event says so. So connections are PROBED with server raycasts at chest height:
--   * a connection a bot got stuck on (BotCommands, Bot:_ZoneGiveUpConnection through BlockEdge) is
--     probed at once: blocked by geometry -> removed for everyone (BlockEdge until it is), clear -> the penalty
--     stays (crowding, a ledge), and it is probed again later
--   * removed connections are probed again every RECHECK seconds: clear again -> restored (Unblock)
--   * the latent connections of a baked mesh (through a destructible obstacle, tools/navbake) are probed every
--     LATENT_RECHECK seconds: clear -> opened (AddEdge)
-- A probe is one ray per segment (corners included); PROBES_PER_TICK rays a tick keep it cheap.

local TICK = 0.25             -- seconds between probe ticks
local PROBES_PER_TICK = 6     -- connections probed per tick
local RECHECK = 20.0          -- seconds before a removed connection is probed again
local LATENT_RECHECK = 12.0   -- seconds between probes of a latent connection
local RAY_HEIGHT = 1.1        -- metres above the points the ray runs (a soldier's chest)
local HIT_MARGIN = 0.6        -- metres from either end a hit must lie to count (the ground at the ends)

function NavDynamic:__init()
	self.m_Queue = {}       -- { Mesh, A, B, Kind, Entry } to probe
	self.m_Queued = {}      -- "A-B" -> true
	self.m_Removed = {}     -- "A-B" -> { Mesh, A, B, At }
	self.m_Latent = {}      -- from the mesh: { a, b, length, corners (Vec3[]), At }
	self.m_LatentIndex = 1
	self.m_NextTick = 0.0
	self.m_Opened = 0
	self.m_Restored = 0
	self.m_Confirmed = 0
	-- Raycasts only in the pass fun-bots does its own in (UpdatePass_PostFrame): from Engine:Update the
	-- server deadlocked (main thread waiting in the engine, 0 % CPU) minutes into a round.
	Events:Subscribe('UpdateManager:Update', self, function(p_Self, p_DeltaTime, p_Pass)
		if p_Pass == UpdatePass.UpdatePass_PostFrame then p_Self:OnEngineUpdate(p_DeltaTime) end
	end)
	Events:Subscribe('Level:Destroy', self, self.OnLevelDestroy)
end

function NavDynamic:OnLevelDestroy()
	self.m_Queue, self.m_Queued, self.m_Removed, self.m_Latent = {}, {}, {}, {}
	self.m_LatentIndex = 1
end

local function _Key(p_A, p_B)
	if p_A > p_B then p_A, p_B = p_B, p_A end
	return p_A .. '-' .. p_B
end

---Called after the mesh was built (NavZones:OnLoadFinished): takes over its latent connections.
function NavDynamic:OnMeshBuilt()
	self:OnLevelDestroy()
	local s_Mesh = m_NavZones:GetMesh()
	local s_Dynamic = m_NavZones:GetDynamic()
	if s_Mesh == nil or s_Dynamic == nil or type(s_Dynamic.latent) ~= 'table' then return end
	for _, l_Latent in ipairs(s_Dynamic.latent) do
		local s_Corners = {}
		for _, l_Corner in ipairs(l_Latent.corners or {}) do
			s_Corners[#s_Corners + 1] = Vec3(tonumber(l_Corner[1]) or 0, tonumber(l_Corner[2]) or 0, tonumber(l_Corner[3]) or 0)
		end
		self.m_Latent[#self.m_Latent + 1] = {
			A = math.floor(l_Latent.a) + 1, B = math.floor(l_Latent.b) + 1,
			Length = tonumber(l_Latent.length) or 10.0, Corners = s_Corners, At = 0.0,
		}
	end
	m_Logger:Write(#self.m_Latent .. ' latent connections to watch')
	self:_LoadLearned()
end

---Connections found blocked by geometry are kept in mod.db (<mesh table>_blocks) and applied on the next
---load of the mesh: a fence the bake did not know is learned once, not every round.
function NavDynamic:_BlocksTable()
	local s_Table = m_NavZones:GetMeshTable()
	local s_Mesh = m_NavZones:GetMesh()
	if s_Table == nil or s_Mesh == nil then return nil end
	-- keyed by point index, so the table belongs to one bake: a rebaked mesh gets a fresh one (the old pairs
	-- would land on arbitrary connections of the new mesh)
	return string.format('%s_blocks_%d', s_Table, #s_Mesh.Points)
end

function NavDynamic:_LoadLearned()
	local s_Table = self:_BlocksTable()
	local s_Mesh = m_NavZones:GetMesh()
	if s_Table == nil or s_Mesh == nil or not SQL:Open() then return end
	local s_Exists = SQL:Query("select name from sqlite_master where type='table' and name='" .. s_Table .. "'")
	local s_Count = 0
	if s_Exists and #s_Exists > 0 then
		for _, l_Row in ipairs(SQL:Query('SELECT a, b FROM ' .. s_Table) or {}) do
			local s_A, s_B = math.tointeger(tonumber(l_Row.a) or 0), math.tointeger(tonumber(l_Row.b) or 0)
			local s_Edge = s_A and s_B and m_NavZones:EdgeBetween(s_Mesh, s_A, s_B)
			if s_Edge ~= nil then
				local s_Guard = 0
				while not s_Edge.Removed and s_Guard < 3 do
					m_NavZones:BlockEdge(s_Mesh, s_A, s_B)
					s_Guard = s_Guard + 1
				end
				self.m_Removed[_Key(s_A, s_B)] = { Mesh = s_Mesh, A = s_A, B = s_B, At = 0.0 }
				s_Count = s_Count + 1
			end
		end
	end
	SQL:Close()
	if s_Count > 0 then m_Logger:Write(s_Count .. ' learned blocks applied from ' .. s_Table) end
end

function NavDynamic:_Learn(p_A, p_B, p_Blocked)
	local s_Table = self:_BlocksTable()
	if s_Table == nil or not SQL:Open() then return end
	SQL:Query('CREATE TABLE IF NOT EXISTS ' .. s_Table .. ' (a INTEGER, b INTEGER, PRIMARY KEY (a, b))')
	local s_A, s_B = math.min(p_A, p_B), math.max(p_A, p_B)
	if p_Blocked then
		SQL:Query(string.format('INSERT OR IGNORE INTO %s (a, b) VALUES (%d, %d)', s_Table, s_A, s_B))
	else
		SQL:Query(string.format('DELETE FROM %s WHERE a = %d AND b = %d', s_Table, s_A, s_B))
	end
	SQL:Close()
end

---Whether the mesh is the one of this level, or that one with the paths (NavRoutes:WalkMesh, for ordered ways). Their
---connections can share one list: the points of the paths have numbers of their own.
local function _IsCurrent(p_Mesh)
	return p_Mesh == m_NavZones:GetMesh() or p_Mesh == m_NavRoutes:WalkMesh()
end

---A bot got stuck on the connection A-B: probe it now.
---@param p_Mesh NavZone the mesh the connection is in
---@param p_A integer
---@param p_B integer
function NavDynamic:ReportStuck(p_Mesh, p_A, p_B)
	local s_Mesh = p_Mesh
	if s_Mesh == nil or s_Mesh.Points[p_A] == nil or s_Mesh.Points[p_B] == nil then return end
	local s_Key = _Key(p_A, p_B)
	if self.m_Queued[s_Key] then return end
	self.m_Queued[s_Key] = true
	table.insert(self.m_Queue, 1, { Mesh = s_Mesh, A = p_A, B = p_B, Kind = 'stuck' })
end

---Whether a ray at chest height from p_From to p_To hits geometry (not characters, not water).
local function _Blocked(p_From, p_To)
	local s_Flags = RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll | RayCastFlags.DontCheckWater
		| RayCastFlags.DontCheckPhantoms
	---@cast s_Flags RayCastFlags
	local s_Start = p_From + Vec3(0, RAY_HEIGHT, 0)
	local s_End = p_To + Vec3(0, RAY_HEIGHT, 0)
	local s_Hits = RaycastManager:CollisionRaycast(s_Start, s_End, 1, 0, s_Flags)
	local s_Hit = s_Hits and s_Hits[1]
	if s_Hit == nil then return false end
	local s_Pos = s_Hit.position
	return s_Pos:Distance(s_Start) > HIT_MARGIN and s_Pos:Distance(s_End) > HIT_MARGIN
end

---Walks the segments of a connection: the points and the corners between them.
---@return boolean blocked
local function _ProbeWay(p_From, p_Corners, p_To)
	local s_Prev = p_From
	for l_Index = 1, #p_Corners do
		if _Blocked(s_Prev, p_Corners[l_Index]) then return true end
		s_Prev = p_Corners[l_Index]
	end
	return _Blocked(s_Prev, p_To)
end

function NavDynamic:_Probe(p_Job, p_Now)
	local s_Mesh = p_Job.Mesh
	if p_Job.Kind == 'latent' then
		local s_Latent = p_Job.Entry
		s_Latent.At = p_Now
		local s_A, s_B = s_Mesh.Points[s_Latent.A], s_Mesh.Points[s_Latent.B]
		if s_A == nil or s_B == nil then return end
		if not _ProbeWay(s_A.Position, s_Latent.Corners, s_B.Position) then
			if m_NavZones:AddEdge(s_Mesh, s_Latent.A, s_Latent.B, s_Latent.Length, s_Latent.Corners) then
				self.m_Opened = self.m_Opened + 1
			end
			s_Latent.Done = true
		end
		return
	end
	local s_Edge = m_NavZones:EdgeBetween(s_Mesh, p_Job.A, p_Job.B)
	if s_Edge == nil then return end
	local s_Blocked = _ProbeWay(s_Mesh.Points[p_Job.A].Position, s_Edge.Corners, s_Mesh.Points[p_Job.B].Position)
	local s_Key = _Key(p_Job.A, p_Job.B)
	if s_Blocked then
		-- geometry in the way: give it up until BlockEdge removes it (it keeps the only way between two parts)
		local s_Guard = 0
		while not s_Edge.Removed and s_Guard < 3 do
			m_NavZones:BlockEdge(s_Mesh, p_Job.A, p_Job.B)
			s_Guard = s_Guard + 1
		end
		self.m_Confirmed = self.m_Confirmed + 1
		self.m_Removed[s_Key] = { Mesh = s_Mesh, A = p_Job.A, B = p_Job.B, At = p_Now }
		if p_Job.Kind == 'stuck' and s_Mesh == m_NavZones:GetMesh() then self:_Learn(p_Job.A, p_Job.B, true) end
		m_Logger:Write('connection ' .. p_Job.A .. '-' .. p_Job.B .. ' blocked by geometry' .. (s_Edge.Removed and ', removed' or ', kept (only way)'))
	elseif p_Job.Kind == 'stuck' then
		-- nothing at chest height, yet a bot got stuck on it (a low prop, a crowd): the squad leader AI already
		-- gave the connection up for this session; keep it on the recheck list so it comes back when clear
		if s_Edge.Removed and self.m_Removed[s_Key] == nil then
			self.m_Removed[s_Key] = { Mesh = s_Mesh, A = p_Job.A, B = p_Job.B, At = p_Now }
		end
	elseif p_Job.Kind == 'recheck' then
		if m_NavZones:Unblock(s_Mesh, p_Job.A, p_Job.B) then self.m_Restored = self.m_Restored + 1 end
		self.m_Removed[s_Key] = nil
		if s_Mesh == m_NavZones:GetMesh() then self:_Learn(p_Job.A, p_Job.B, false) end
	end
end

function NavDynamic:OnEngineUpdate(p_DeltaTime)
	local s_Now = m_Utilities:GetTime()
	if s_Now < self.m_NextTick then return end
	self.m_NextTick = s_Now + TICK
	local s_Mesh = m_NavZones:GetMesh()
	if s_Mesh == nil then return end

	-- removed connections come up for a recheck
	for l_Key, l_Removed in pairs(self.m_Removed) do
		if not _IsCurrent(l_Removed.Mesh) then
			self.m_Removed[l_Key] = nil
		elseif s_Now - l_Removed.At > RECHECK and not self.m_Queued[l_Key] then
			self.m_Queued[l_Key] = true
			self.m_Queue[#self.m_Queue + 1] = { Mesh = l_Removed.Mesh, A = l_Removed.A, B = l_Removed.B, Kind = 'recheck' }
			l_Removed.At = s_Now
		end
	end
	-- latent connections, a few per tick, round robin
	local s_Added = 0
	for _ = 1, #self.m_Latent do
		if s_Added >= 2 then break end
		local s_Latent = self.m_Latent[self.m_LatentIndex]
		self.m_LatentIndex = self.m_LatentIndex % #self.m_Latent + 1
		if s_Latent ~= nil and not s_Latent.Done and s_Now - s_Latent.At > LATENT_RECHECK then
			s_Latent.At = s_Now
			self.m_Queue[#self.m_Queue + 1] = { Mesh = s_Mesh, Kind = 'latent', Entry = s_Latent, A = s_Latent.A, B = s_Latent.B }
			s_Added = s_Added + 1
		end
	end

	for _ = 1, PROBES_PER_TICK do
		local s_Job = table.remove(self.m_Queue, 1)
		if s_Job == nil then break end
		if s_Job.Kind ~= 'latent' then self.m_Queued[_Key(s_Job.A, s_Job.B)] = nil end
		if _IsCurrent(s_Job.Mesh) then self:_Probe(s_Job, s_Now) end
	end
end

---A status line (for another mod's status view).
function NavDynamic:Summary()
	return string.format('%d latent, %d opened, %d blocked, %d restored', #self.m_Latent, self.m_Opened, self.m_Confirmed, self.m_Restored)
end

if g_NavDynamic == nil then
	---@type NavDynamic
	g_NavDynamic = NavDynamic()
end

return g_NavDynamic
