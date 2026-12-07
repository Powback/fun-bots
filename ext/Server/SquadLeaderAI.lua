---@class SquadLeaderAI
---@overload fun():SquadLeaderAI
SquadLeaderAI = class('SquadLeaderAI')

-- The squad leader of a bot squad, as a squad leader: the commander (CommanderAI, or a human in the browser
-- through the executor) gives the SQUAD an objective; the leader runs it with its people.
--
--   gather   the squad forms up on the leader before it moves out
--   move     the leader walks the mesh route (CommanderExecutor), the members follow the leader
--   engage   at the objective: the members take positions around it (attack: inside the flag radius, defend:
--            a loose perimeter), the leader holds the middle
--   care     a medic goes to a downed or badly hurt squad mate and revives / heals it; a rifleman resupplies
--            mates that are low on ammo (RealityMod's own functions, over RMCommander:* events)
--   rally    with the squad together and no enemy near, the leader puts a rally point down (cooldown)
--   fob      the logistics objective: drop the supplies carried from main, place the FOB, build it, hold it
--
-- Kits are roles: the leader takes the squad leader kit, the first member the medic kit, the second the
-- automatic rifleman kit, the rest rifleman (ammo bags) - handed to RealityMod on every spawn.

---@type Logger
local m_Logger = Logger('SquadLeaderAI', true)
---@type BotManager
local m_BotManager = require('BotManager')
---@type Utilities
local m_Utilities = require('__shared/Utilities')

local TICK = 0.5               -- seconds between squad updates
local ARRIVE = 8.0             -- metres: the leader is at the objective
local SPREAD_ATTACK = 9.0      -- metres: members around an attacked flag
local SPREAD_DEFEND = 16.0     -- metres: members around a defended point
local GATHER_RANGE = 25.0      -- metres: the squad counts as together
local GATHER_WAIT = 20.0       -- seconds the leader waits for stragglers at most
local REGROUP_SPREAD = 60.0    -- metres: a member farther than this from the leader is called back
local RALLY_COOLDOWN = 150.0   -- RealityMod's rallyPointCooldownTimer
local RALLY_ENEMY_RANGE = 55.0 -- RM refuses with an enemy within 50 m
local CARE_RANGE = 2.2         -- metres: stand at the mate for revive / heal / ammo
local HURT_BELOW = 45          -- HP: a mate below this gets the medic
local REVIVE_WAIT = 4.0        -- seconds a bot lies down before a medic goes (RM: a human would call)
local AMMO_LOW_MAGS = 1        -- spare magazines below which a rifleman resupplies the mate
local REPLAN_MEMBERS = 15.0    -- seconds between re-placing members at the objective
local STUCK_SECONDS = 8.0      -- a leader without a metre of progress for this long gives its connection up

local KIT_ROLES = { 'Medic', 'AutomaticRifleman', 'Rifleman', 'Rifleman', 'Rifleman', 'Rifleman', 'Rifleman', 'Rifleman' }

function SquadLeaderAI:__init()
	self.m_Squads = {}  -- "team:squad" -> state
	self.m_Next = 0.0
	self.m_Results = {} -- playerId -> last logistics result
	-- the same pass as the bots' own update (routes raycast the ground): never from Engine:Update
	Events:Subscribe('UpdateManager:Update', self, function(p_Self, p_DeltaTime, p_Pass)
		if p_Pass == UpdatePass.UpdatePass_PostFrame then p_Self:OnEngineUpdate(p_DeltaTime) end
	end)
	Events:Subscribe('Level:Destroy', self, function(p_Self) p_Self.m_Squads = {} end)
	Events:Subscribe('RMCommander:LogisticsResult', self, self.OnLogisticsResult)
end

---Ids cross mod boundaries as floats (3.0): the key is always made of integers.
local function _Key(p_Team, p_Squad)
	local s_Team = math.tointeger(tonumber(p_Team) or 0) or math.floor(tonumber(p_Team) or 0)
	local s_Squad = math.tointeger(tonumber(p_Squad) or 0) or math.floor(tonumber(p_Squad) or 0)
	return string.format('%d:%d', s_Team, s_Squad)
end

local function _State(self, p_Team, p_Squad)
	local s_Key = _Key(p_Team, p_Squad)
	local s_State = self.m_Squads[s_Key]
	if s_State == nil then
		s_State = { Team = p_Team, Squad = p_Squad, Objective = nil, Phase = 'idle', LeaderId = nil, OrderId = nil,
			RallyAt = -1000.0, Placed = {}, Following = {}, Care = nil, GatherSince = nil, LastPlace = 0.0, Done = false }
		self.m_Squads[s_Key] = s_State
	end
	return s_State
end

---The commander's objective for a squad: { kind = attack|defend|move|hold|fob|regroup, x, y, z, ref, orderId }
function SquadLeaderAI:SetObjective(p_Team, p_Squad, p_Objective)
	local s_State = _State(self, p_Team, p_Squad)
	local s_Old = s_State.Objective
	local s_Same = s_Old ~= nil and p_Objective ~= nil and s_Old.kind == p_Objective.kind
		and math.abs(s_Old.x - p_Objective.x) < 3 and math.abs(s_Old.z - p_Objective.z) < 3
	s_State.Objective = p_Objective
	s_State.OrderId = p_Objective and p_Objective.orderId or s_State.OrderId
	if not s_Same then
		s_State.Phase = p_Objective == nil and 'idle' or (p_Objective.kind == 'hold' and 'hold' or 'gather')
		s_State.GatherSince = nil
		s_State.Placed = {}
		s_State.Done = false
		s_State.Reported = nil
	end
end

---A human took the squad (an order of theirs): the squad leader AI lets go of it, its members stop
---following the leader, and nothing is re-applied until the commander AI assigns the squad again.
function SquadLeaderAI:Release(p_Team, p_Squad)
	local s_State = self.m_Squads[_Key(p_Team, p_Squad)]
	if s_State == nil then return end
	s_State.Objective = nil
	s_State.Phase = 'idle'
	s_State.Care = nil
	s_State.Placed = {}
	for _, l_Bot in ipairs(m_BotManager:GetBots(s_State.Team)) do
		if l_Bot.m_Player ~= nil and l_Bot.m_Player.squadId == s_State.Squad and l_Bot._FollowTargetPlayer ~= nil then
			l_Bot._FollowTargetPlayer = nil
			l_Bot._FollowWayPoints = {}
		end
	end
	s_State.Following = {}
end

function SquadLeaderAI:GetObjective(p_Team, p_Squad)
	local s_State = self.m_Squads[_Key(p_Team, p_Squad)]
	return s_State and s_State.Objective or nil
end

---The kit a bot should spawn with: its role in the squad.
function SquadLeaderAI:KitFor(p_Bot)
	local s_Player = p_Bot.m_Player
	if s_Player == nil or s_Player.squadId == 0 then return nil end
	if s_Player.isSquadLeader then return 'SquadLeader' end
	local s_Members = {}
	for _, l_Bot in ipairs(m_BotManager:GetBots(s_Player.teamId)) do
		if l_Bot.m_Player ~= nil and l_Bot.m_Player.squadId == s_Player.squadId and not l_Bot.m_Player.isSquadLeader then
			s_Members[#s_Members + 1] = l_Bot.m_Player.id
		end
	end
	table.sort(s_Members)
	for l_Index, l_Id in ipairs(s_Members) do
		if l_Id == s_Player.id then return KIT_ROLES[l_Index] or 'Rifleman' end
	end
	return 'Rifleman'
end

function SquadLeaderAI:OnLogisticsResult(p_PlayerId, p_What, p_Ok, p_Text)
	local s_Id = math.tointeger(tonumber(p_PlayerId) or -1) or -1
	self.m_Results[s_Id] = { What = p_What, Ok = p_Ok, Text = p_Text, At = m_Utilities:GetTime() }
	if p_What == 'fob' or p_What == 'rally' or p_What == 'revive' then
		m_Logger:Write(string.format('%s by %d: %s %s', p_What, s_Id, p_Ok and 'ok' or 'no', tostring(p_Text)))
	end
end

-- ─── helpers ────────────────────────────────────────────────────────────────

local function _Pos(p_Bot)
	local s_Soldier = p_Bot.m_Player and p_Bot.m_Player.soldier
	return s_Soldier and s_Soldier.worldTransform.trans or nil
end

---Distance on the map (the objective's height is a flag's, the squad stands on whatever floor is there).
local function _Flat(p_A, p_B)
	return math.sqrt((p_A.x - p_B.x) ^ 2 + (p_A.z - p_B.z) ^ 2)
end

local function _Alive(p_Bot)
	return p_Bot.m_Player ~= nil and p_Bot.m_Player.soldier ~= nil and not p_Bot:IsInactive()
end

local function _Members(p_Team, p_Squad)
	local s_All, s_Alive = {}, {}
	for _, l_Bot in ipairs(m_BotManager:GetBots(p_Team)) do
		if l_Bot.m_Player ~= nil and l_Bot.m_Player.squadId == p_Squad then
			s_All[#s_All + 1] = l_Bot
			if _Alive(l_Bot) then s_Alive[#s_Alive + 1] = l_Bot end
		end
	end
	table.sort(s_All, function(a, b) return a.m_Player.id < b.m_Player.id end)
	table.sort(s_Alive, function(a, b) return a.m_Player.id < b.m_Player.id end)
	return s_All, s_Alive
end

local function _EnemyNear(p_Team, p_Position, p_Range)
	for _, l_Player in pairs(PlayerManager:GetPlayers()) do
		if l_Player.teamId ~= p_Team and l_Player.teamId ~= 0 and l_Player.soldier ~= nil
			and l_Player.soldier.worldTransform.trans:Distance(p_Position) <= p_Range then
			return true
		end
	end
	return false
end

local function _Kit(p_Bot)
	local s_RM = g_CommanderAI and g_CommanderAI:Kits() or {}
	return s_RM[p_Bot.m_Player.id] or ''
end

local function _SpareMags(p_Bot)
	local s_Soldier = p_Bot.m_Player.soldier
	local s_Weapons = s_Soldier and s_Soldier.weaponsComponent and s_Soldier.weaponsComponent.weapons
	local s_Primary = s_Weapons and s_Weapons[1]
	if s_Primary == nil or s_Primary.primaryAmmo == nil or s_Primary.primaryAmmo <= 0 then return 99 end
	return math.floor((s_Primary.secondaryAmmo or 0) / s_Primary.primaryAmmo)
end

---Walk a bot somewhere over the mesh (CommanderExecutor). Returns true when a route was found.
local function _Walk(p_Bot, p_Tag, p_Target)
	if g_CommanderExecutor == nil then return false end
	local s_Points = g_CommanderExecutor:RouteBot(p_Bot, p_Target)
	if s_Points == nil then return false end
	g_CommanderExecutor:CommandBot(p_Bot, p_Tag, s_Points)
	return true
end

local function _Hold(p_Bot, p_Tag)
	if g_CommanderExecutor ~= nil then g_CommanderExecutor:CommandBot(p_Bot, p_Tag, {}) end
end

local function _Follow(self, p_State, p_Bot, p_Leader)
	if p_State.Following[p_Bot.m_Player.id] == p_Leader.m_Player.id and p_Bot._FollowTargetPlayer == p_Leader.m_Player then return end
	p_Bot._RemoteWalk = nil
	m_BotManager:SetupBotFollowing(p_Bot, p_Leader.m_Player, 0)
	p_State.Following[p_Bot.m_Player.id] = p_Leader.m_Player.id
end

local function _Unfollow(p_State, p_Bot)
	if p_Bot._FollowTargetPlayer ~= nil then
		p_Bot._FollowTargetPlayer = nil
		p_Bot._FollowWayPoints = {}
	end
	p_State.Following[p_Bot.m_Player.id] = nil
end

---Positions around a point for n members: a ring, facing out.
local function _Ring(p_Centre, p_Radius, p_Count, p_Index)
	local s_Angle = (p_Index - 1) / math.max(1, p_Count) * 2 * math.pi
	return Vec3(p_Centre.x + math.cos(s_Angle) * p_Radius, p_Centre.y, p_Centre.z + math.sin(s_Angle) * p_Radius)
end

local function _Report(p_State, p_Status, p_Note)
	if p_State.OrderId == nil or p_State.Reported == p_Status then return end
	p_State.Reported = p_Status
	Events:Dispatch('RMCommander:OrderStatus', p_State.OrderId, p_Status, p_Note or '')
end

-- ─── the squad leader's update ──────────────────────────────────────────────

function SquadLeaderAI:_Leader(p_State, p_Alive)
	-- the engine's squad leader if alive, else the lowest id, and ask the engine to make it the leader
	local s_Leader = nil
	for _, l_Bot in ipairs(p_Alive) do
		if l_Bot.m_Player.isSquadLeader then s_Leader = l_Bot break end
	end
	if s_Leader == nil and #p_Alive > 0 then
		s_Leader = p_Alive[1]
		pcall(function() s_Leader.m_Player:SetSquadLeader(true, false) end)
	end
	if s_Leader ~= nil and p_State.LeaderId ~= s_Leader.m_Player.id then
		p_State.LeaderId = s_Leader.m_Player.id
		p_State.Placed = {}
		if p_State.Phase == 'engage' then p_State.Phase = 'gather' end
	end
	return s_Leader
end

function SquadLeaderAI:_Care(p_State, p_Leader, p_All, p_Alive, p_Now)
	-- one care task at a time: revive beats heal beats ammo; the carer is the medic (or anyone for ammo)
	local s_Care = p_State.Care
	if s_Care ~= nil then
		local s_Carer, s_Target = s_Care.Carer, s_Care.Target
		if not s_Care.Logged then
			s_Care.Logged = true
			m_Logger:Write(string.format('squad %d/%d: %s %s -> %s', p_State.Team, p_State.Squad, s_Care.What, tostring(s_Carer.m_Player.name), tostring(s_Target.m_Player.name)))
		end
		local s_CarerPos = _Alive(s_Carer) and _Pos(s_Carer) or nil
		local s_TargetPos = nil
		if s_Care.What == 'revive' then
			local s_Corpse = s_Target.m_Player and s_Target.m_Player.corpse
			if s_Corpse ~= nil and s_Corpse.isManDown and not s_Corpse.isDead then s_TargetPos = s_Corpse.worldTransform.trans end
		else
			s_TargetPos = _Alive(s_Target) and _Pos(s_Target) or nil
		end
		local s_Over = s_CarerPos == nil or s_TargetPos == nil or p_Now - s_Care.Since > 60.0
		if not s_Over and s_Care.What == 'heal' and s_Target.m_Player.soldier.health >= 90 then s_Over = true end
		if not s_Over and s_Care.What == 'resupply' and (s_Care.Given or false) then s_Over = true end
		if not s_Over and s_Care.What == 'revive' and s_Target.m_Player.soldier ~= nil then s_Over = true end
		if s_Over then
			p_State.Care = nil
			p_State.Placed[s_Carer.m_Player.id] = nil -- it gets a fresh position
			return
		end
		if s_CarerPos:Distance(s_TargetPos) > CARE_RANGE then
			if p_Now - (s_Care.Walked or 0) > 6.0 then
				s_Care.Walked = p_Now
				if not _Walk(s_Carer, 'care', s_TargetPos) then p_State.Care = nil end
			end
		else
			_Hold(s_Carer, 'care')
			if p_Now - (s_Care.Acted or 0) >= 1.0 then
				s_Care.Acted = p_Now
				if s_Care.What == 'revive' then
					Events:Dispatch('RMCommander:Revive', s_Carer.m_Player.id, s_Target.m_Player.id)
				elseif s_Care.What == 'heal' then
					Events:Dispatch('RMCommander:Heal', s_Carer.m_Player.id, s_Target.m_Player.id)
				else
					Events:Dispatch('RMCommander:Resupply', s_Carer.m_Player.id, s_Target.m_Player.id)
					s_Care.Given = true
				end
			end
		end
		return
	end

	-- somebody down? (bots go man-down in the engine; RealityMod never hears, so nobody else would come)
	local s_Medic = nil
	for _, l_Bot in ipairs(p_Alive) do
		if _Kit(l_Bot):lower():find('medic') then s_Medic = l_Bot break end
	end
	if s_Medic ~= nil then
		for _, l_Bot in ipairs(p_All) do
			local s_Corpse = l_Bot.m_Player.corpse
			if l_Bot ~= s_Medic and l_Bot.m_Player.soldier == nil and s_Corpse ~= nil and s_Corpse.isManDown and not s_Corpse.isDead then
				l_Bot.m_DownSince = l_Bot.m_DownSince or p_Now
				local s_Pos = s_Corpse.worldTransform.trans
				if p_Now - l_Bot.m_DownSince >= REVIVE_WAIT and _Pos(s_Medic):Distance(s_Pos) < 80.0 then
					p_State.Care = { What = 'revive', Carer = s_Medic, Target = l_Bot, Since = p_Now }
					return
				end
			else
				l_Bot.m_DownSince = nil
			end
		end
		for _, l_Bot in ipairs(p_Alive) do
			if l_Bot ~= s_Medic and l_Bot.m_Player.soldier.health < HURT_BELOW and _Pos(s_Medic):Distance(_Pos(l_Bot)) < 60.0 then
				p_State.Care = { What = 'heal', Carer = s_Medic, Target = l_Bot, Since = p_Now }
				return
			end
		end
	end
	-- low on ammo? a rifleman (ammo bag) goes over
	for _, l_Bot in ipairs(p_Alive) do
		if _SpareMags(l_Bot) < AMMO_LOW_MAGS then
			for _, l_Giver in ipairs(p_Alive) do
				local s_Kit = _Kit(l_Giver):lower()
				if l_Giver ~= l_Bot and (s_Kit == '' or s_Kit:find('rifleman')) and _Pos(l_Giver):Distance(_Pos(l_Bot)) < 60.0 then
					p_State.Care = { What = 'resupply', Carer = l_Giver, Target = l_Bot, Since = p_Now }
					return
				end
			end
		end
	end
end

function SquadLeaderAI:_Rally(p_State, p_Leader, p_Alive, p_Now)
	if p_Now - p_State.RallyAt < RALLY_COOLDOWN then return end
	local s_Pos = _Pos(p_Leader)
	local s_Near = 0
	for _, l_Bot in ipairs(p_Alive) do
		if l_Bot ~= p_Leader and _Pos(l_Bot):Distance(s_Pos) <= 20.0 then s_Near = s_Near + 1 end
	end
	if s_Near < 1 or _EnemyNear(p_State.Team, s_Pos, RALLY_ENEMY_RANGE) then return end
	p_State.RallyAt = p_Now
	Events:Dispatch('RMCommander:PlaceRally', p_Leader.m_Player.id)
end

function SquadLeaderAI:_Update(p_State, p_Now)
	local s_Objective = p_State.Objective
	local s_All, s_Alive = _Members(p_State.Team, p_State.Squad)
	if #s_Alive == 0 then
		if s_Objective ~= nil and #s_All > 0 and not p_State.Done then _Report(p_State, 'failed', 'squad wiped out') end
		p_State.Phase = s_Objective and 'gather' or 'idle'
		p_State.Placed = {}
		return
	end
	local s_Leader = self:_Leader(p_State, s_Alive)
	if s_Leader == nil or s_Objective == nil then return end
	local s_LeaderPos = _Pos(s_Leader)
	local s_Target = Vec3(s_Objective.x, s_Objective.y, s_Objective.z)
	local s_Care = p_State.Care

	-- the leader never does care tasks itself unless it is the only one; care runs beside the phase
	self:_Care(p_State, s_Leader, s_All, s_Alive, p_Now)
	s_Care = p_State.Care

	if p_State.Phase == 'hold' then
		for _, l_Bot in ipairs(s_Alive) do
			if not (s_Care and s_Care.Carer == l_Bot) then _Unfollow(p_State, l_Bot); _Hold(l_Bot, 'hold') end
		end
		_Report(p_State, 'done', 'holding')
		return
	end

	if p_State.Phase == 'gather' then
		p_State.GatherSince = p_State.GatherSince or p_Now
		_Hold(s_Leader, 'gather')
		local s_Together = true
		for _, l_Bot in ipairs(s_Alive) do
			if l_Bot ~= s_Leader and not (s_Care and s_Care.Carer == l_Bot) then
				_Follow(self, p_State, l_Bot, s_Leader)
				if _Pos(l_Bot):Distance(s_LeaderPos) > GATHER_RANGE then s_Together = false end
			end
		end
		if s_Together or p_Now - p_State.GatherSince > GATHER_WAIT or _Flat(s_LeaderPos, s_Target) < ARRIVE * 3 then
			p_State.Phase = 'move'
			p_State.MovedAt = nil
		end
		return
	end

	if p_State.Phase == 'move' then
		if _Flat(s_LeaderPos, s_Target) <= ARRIVE or (s_Objective.kind == 'regroup') then
			p_State.Phase = 'engage'
			p_State.Placed = {}
			p_State.LastPlace = 0.0
			_Hold(s_Leader, 'engage')
			if s_Objective.kind == 'fob' then
				Events:Dispatch('RMCommander:DropCrates', s_Leader.m_Player.id)
				Events:Dispatch('RMCommander:PlaceFob', s_Leader.m_Player.id)
				p_State.FobAt = p_Now
			end
			return
		end
		-- The leader walks. Stuck (no metre of progress in STUCK_SECONDS): the connection it is on is given
		-- up for everyone (NavDynamic probes it: geometry -> removed and learned) and it is routed around.
		-- Otherwise re-route every 20 s or when its points ran out.
		-- Stuck = no progress towards the next way-point for STUCK_SECONDS. Position change alone misses the
		-- common case: a bot sliding along a fence moves a metre a second and gets nowhere (three squads
		-- circled the US base's north wall for ten minutes without one stuck report).
		local s_Stuck = false
		local s_Next = s_Leader._FollowWayPoints and s_Leader._FollowWayPoints[1]
		local s_ToNext = (s_Next ~= nil and s_Next.Position ~= nil) and _Flat(s_LeaderPos, s_Next.Position) or nil
		if s_ToNext == nil or p_State.NextRef ~= s_Next or s_ToNext < (p_State.BestToNext or math.huge) - 1.0 then
			p_State.NextRef, p_State.BestToNext, p_State.AnchorAt = s_Next, s_ToNext, p_Now
		elseif p_Now - p_State.AnchorAt > STUCK_SECONDS then
			s_Stuck = true
			p_State.AnchorAt = p_Now
			p_State.BestToNext = s_ToNext
			if s_Next ~= nil and s_Next.EdgeFrom ~= nil and s_Next.EdgeTo ~= nil and g_CommanderExecutor ~= nil then
				local s_Mesh = require('NavZones'):GetMesh()
				if s_Mesh ~= nil then
					require('NavZones'):BlockEdge(s_Mesh, s_Next.EdgeFrom, s_Next.EdgeTo)
					if g_NavDynamic ~= nil then g_NavDynamic:ReportStuck(s_Next.EdgeFrom, s_Next.EdgeTo) end
				end
			end
			m_Logger:Write(string.format('squad %d/%d: %s stuck, rerouting', p_State.Team, p_State.Squad, s_Leader.m_Player.name))
		end
		if s_Stuck or p_State.MovedAt == nil or p_Now - p_State.MovedAt > 20.0 or (s_Leader._RemoteWalk ~= nil and #s_Leader._FollowWayPoints == 0) then
			p_State.MovedAt = p_Now
			if not _Walk(s_Leader, 'move', s_Target) then
				_Report(p_State, 'failed', 'no route for the squad leader')
				p_State.Phase = 'hold'
				return
			end
			_Report(p_State, 'executing', string.format('%s leads %d', s_Leader.m_Player.name, #s_Alive))
		end
		for _, l_Bot in ipairs(s_Alive) do
			if l_Bot ~= s_Leader and not (s_Care and s_Care.Carer == l_Bot) then
				-- a straggler far behind walks its own route instead of tracing the leader's crumbs
				if _Pos(l_Bot):Distance(s_LeaderPos) > REGROUP_SPREAD then
					if p_Now - (l_Bot.m_StragglerAt or 0) > 15.0 then
						l_Bot.m_StragglerAt = p_Now
						_Unfollow(p_State, l_Bot)
						_Walk(l_Bot, 'catchup', s_LeaderPos)
					end
				else
					_Follow(self, p_State, l_Bot, s_Leader)
				end
			end
		end
		self:_Rally(p_State, s_Leader, s_Alive, p_Now)
		return
	end

	if p_State.Phase == 'engage' then
		local s_Radius = s_Objective.kind == 'attack' and SPREAD_ATTACK or SPREAD_DEFEND
		if s_Objective.kind == 'attack' and s_Objective.radius then s_Radius = math.min(SPREAD_ATTACK, s_Objective.radius * 0.5) end
		if p_Now - p_State.LastPlace > REPLAN_MEMBERS then
			p_State.LastPlace = p_Now
			local s_Index = 0
			for _, l_Bot in ipairs(s_Alive) do
				if l_Bot ~= s_Leader and not (s_Care and s_Care.Carer == l_Bot) then
					s_Index = s_Index + 1
					local s_Spot = _Ring(s_Target, s_Radius, #s_Alive - 1, s_Index)
					if p_State.Placed[l_Bot.m_Player.id] == nil or _Pos(l_Bot):Distance(s_Spot) > s_Radius * 1.5 then
						_Unfollow(p_State, l_Bot)
						if _Walk(l_Bot, 'post', s_Spot) then p_State.Placed[l_Bot.m_Player.id] = s_Spot end
					end
				end
			end
			if _Flat(s_LeaderPos, s_Target) > ARRIVE * 2 then _Walk(s_Leader, 'post', s_Target) end
		end
		if not p_State.Done then
			p_State.Done = true
			_Report(p_State, 'done', string.format('%s at %s with %d', s_Leader.m_Player.name, tostring(s_Objective.ref or 'the objective'), #s_Alive))
		end
		self:_Rally(p_State, s_Leader, s_Alive, p_Now)
		return
	end
end

function SquadLeaderAI:OnEngineUpdate(p_DeltaTime)
	local s_Now = m_Utilities:GetTime()
	if s_Now < self.m_Next then return end
	self.m_Next = s_Now + TICK
	for _, l_State in pairs(self.m_Squads) do
		local s_Ok, s_Error = pcall(self._Update, self, l_State, s_Now)
		if not s_Ok then m_Logger:Error('squad ' .. l_State.Team .. '/' .. l_State.Squad .. ': ' .. tostring(s_Error)) end
	end
	-- a line per squad every 30 s: phase, leader, where it is, what it walks (the state is otherwise invisible)
	if s_Now - (self.m_LastReport or 0) > 30.0 then
		self.m_LastReport = s_Now
		for _, l_State in pairs(self.m_Squads) do
			if l_State.Objective ~= nil then
				local s_All, s_Alive = _Members(l_State.Team, l_State.Squad)
				local s_Leader = nil
				for _, l_Bot in ipairs(s_Alive) do if l_Bot.m_Player.id == l_State.LeaderId then s_Leader = l_Bot end end
				local s_Where = s_Leader and _Pos(s_Leader) or nil
				local s_Shooting, s_Attacking, s_NoShoot = 0, 0, 0
				for _, l_Bot in ipairs(s_Alive) do
					if l_Bot._ShootPlayer ~= nil then s_Shooting = s_Shooting + 1 end
					if g_BotStates ~= nil and l_Bot.m_ActiveState == g_BotStates.States.Attacking then s_Attacking = s_Attacking + 1 end
					if l_Bot._Shoot == false then s_NoShoot = s_NoShoot + 1 end
				end
				m_Logger:Write(string.format('squad %d/%d %s %s -> (%d, %d) %d/%d alive, leader %s at %s, %s way-points%s, targets %d attacking %d noshoot %d',
					l_State.Team, l_State.Squad, tostring(l_State.Phase), tostring(l_State.Objective.kind),
					math.floor(l_State.Objective.x), math.floor(l_State.Objective.z), #s_Alive, #s_All,
					s_Leader and s_Leader.m_Player.name or '-',
					s_Where and string.format('(%d, %d, %d)', math.floor(s_Where.x), math.floor(s_Where.y), math.floor(s_Where.z)) or '-',
					s_Leader and tostring(#(s_Leader._FollowWayPoints or {})) or '-',
					(s_Leader and s_Leader._RemoteWalk == nil) and ', NOT remote-walking' or '',
					s_Shooting, s_Attacking, s_NoShoot))
			end
		end
		local s_Raycasts = require('ServerRaycasts')
		local s_Stats = m_BotManager.m_BotBotStats or {}
		m_Logger:Write(string.format('sight: server raycasts %s, BotsAttackBots %s, bot-bot checks %d, seen %d; calls %s ready %s pairs %s in range %s entries %s',
			tostring(s_Raycasts.m_Enabled), tostring(Config.BotsAttackBots), s_Raycasts.m_BotBotChecks or 0, s_Raycasts.m_BotBotSeen or 0,
			tostring(s_Stats.calls), tostring(s_Stats.ready), tostring(s_Stats.pairs), tostring(s_Stats.inRange), tostring(s_Stats.entries)))
	end
end

---For the status line: phases of the squads of a team.
function SquadLeaderAI:Summary(p_Team)
	local s_Parts = {}
	for _, l_State in pairs(self.m_Squads) do
		if l_State.Team == p_Team and l_State.Objective ~= nil then
			s_Parts[#s_Parts + 1] = string.format('%d:%s/%s', l_State.Squad, l_State.Objective.kind, l_State.Phase)
		end
	end
	table.sort(s_Parts)
	return table.concat(s_Parts, ' ')
end

if g_SquadLeaderAI == nil then
	---@type SquadLeaderAI
	g_SquadLeaderAI = SquadLeaderAI()
end

return g_SquadLeaderAI
