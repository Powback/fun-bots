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

-- transports a squad left as stuck (see WRECK_* below); declared here so every function above them sees the local
local m_Wrecks = {} -- instanceId -> { Pos = Vec3, Entity = entity }
local WRECK_COST = 500.0
-- Narrow passages (vehicle edges the bake marks under 2.0 m clearance): one vehicle at a time. Attempt 77: two RU
-- transports met on the one-lane bridge going opposite ways and blocked each other. A driver claims a narrow edge
-- NARROW_CLAIM before it; a driver finding it claimed by another vehicle parks its route and waits, then goes on
-- when the claim is free, or routes again after NARROW_WAIT. Claims lapse NARROW_STALE after their last refresh.
local m_NarrowClaims = {} -- edge id -> { Vehicle = instanceId, At = time }
local NARROW_CLAIM = 30.0
local NARROW_WAIT = 60.0
local NARROW_STALE = 5.0
local WRECK_RADIUS = 8.0
local WRECK_MOVED = 10.0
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
local FROZEN_SECONDS = 45.0    -- a member with a route pending that has not moved 1.5 m for this long is reported (once per spot)
local FROZEN_MOVE = 1.5
local CONTACT_MEMORY = 12.0    -- seconds a contact lives on after the last sighting
local CONTACT_RANGE = 90.0     -- metres: an enemy seen farther away is reported, not fought as a squad
local COVER_SEARCH = 16.0      -- metres around a bot searched for a cover point
local COVER_SUPPRESSED = 0.4   -- suppression (Suppression.lua) from which an engaging soldier goes to cover after all
local COVER_RECHECK = 10.0     -- seconds before a base-of-fire bot looks for better cover again
local FLANK_OFFSET = 18.0      -- metres beside the enemy the manoeuvre element goes to first
local FLANK_RANGE = 50.0       -- metres from the enemy: farther, the manoeuvre element first bounds cover to cover
local BOUND_STEP = 22.0        -- metres per bound toward the enemy (Advance-Cover, the squad-tactics research)
local BOUND_TIME = 20.0        -- seconds a bound may take before the next one is planned
local FALL_BACK = 30.0         -- metres away from the enemy a beaten squad falls back to (the research: Fall back)
local FALL_BACK_TIME = 25.0    -- seconds a fall back may take; then the contact ends and the squad regroups
local CONTACT_JOIN = 60.0      -- metres from the leader: farther members (just respawned at a main) take no role in the
                               -- drill, they move to the leader (attempt 44: flank leads 100-356 m from their flank point)
local FORMATION_EVERY = 2.5    -- seconds between formation slot updates on the move
local FORMATION_SLOTS = {      -- wedge behind the leader: right, left, rear right, rear left, ... (metres: side, back)
	{ 5.0, 6.0 }, { -5.0, 6.0 }, { 9.0, 12.0 }, { -9.0, 12.0 }, { 3.0, 17.0 }, { -3.0, 17.0 }, { 0.0, 22.0 },
}
local FORMATION_LOST = 45.0    -- metres from the slot: the member routes to the leader instead of beelining
local SUPPRESS_BURST = 5.0     -- seconds a base-of-fire bot keeps firing at a position it lost sight of
local RAYS_PER_TICK = 6        -- cover raycasts per squad and tick
local CONTACT_MAX = 50.0       -- seconds a contact may hold the squad before it pushes on (no stand-offs: two
                               -- squads in cover facing each other froze a whole front for 15 minutes)
local CONTACT_COOLDOWN = 40.0  -- seconds after a contact ended before a new one may start the drill
local CONTACT_NEAR_OBJECTIVE = 70.0 -- metres: this close to the objective the fight is the objective (no drill)
local RIDE_MIN_DISTANCE = 280.0 -- metres: farther objectives are worth a vehicle
local RIDE_VEHICLE_RANGE = 160.0 -- metres: a transport this close to the leader is taken
local MOUNT_TIMEOUT = 45.0     -- seconds to get everybody aboard before leaving the stragglers
local TRANSPORT_REROUTES = 2  -- a stuck transport routes again from where it stands this often before the squad gets out
local RIDE_STUCK = 35.0        -- seconds without progress: get out and walk (a hard first turn crawls)
local RIDE_RETRY = 120.0       -- seconds before a squad looks for a vehicle again after giving one up

local KIT_ROLES = { 'Medic', 'AutomaticRifleman', 'LightAntiTank', 'Rifleman', 'Rifleman', 'Rifleman', 'Rifleman', 'Rifleman' }

-- Armour crews (objective.armour = RealityMod vehicle name): the squad holds RM's key for that vehicle, wears
-- the Crewman kit, mounts it anywhere on the level, drives to a stand-off from the objective and fights from
-- the seats (fun-bots' vehicle attacking per seat). It never dismounts of its own accord: a crew on foot is a
-- wasted key. Without its vehicle (destroyed, not respawned yet) it holds where it is.
local ARMOUR_STANDOFF = 110.0  -- metres short of the objective where the vehicle stops and overwatches
local ARMOUR_CLAIM_RETRY = 20.0 -- seconds between key claims while RM refuses one
local ARMOUR_KIT_RETRY = 30.0  -- seconds between live kit changes for a crew member without the Crewman kit
local ARMOUR_RETRY = 10.0      -- seconds before a crew looks for its vehicle again after losing a ride
local ARMOUR_REROUTES = 3      -- stuck re-routes before the vehicle overwatches where it stands
local ARMOUR_KIT = 'Crewman'

function SquadLeaderAI:__init()
	self.m_Squads = {}  -- "team:squad" -> state
	self.m_Next = 0.0
	self.m_Results = {} -- playerId -> last logistics result
	-- the same pass as the bots' own update (routes raycast the ground): never from Engine:Update
	Events:Subscribe('UpdateManager:Update', self, function(p_Self, p_DeltaTime, p_Pass)
		if p_Pass == UpdatePass.UpdatePass_PostFrame then p_Self:OnEngineUpdate(p_DeltaTime) end
	end)
	Events:Subscribe('Level:Destroy', self, function(p_Self) p_Self.m_Squads = {}; m_Wrecks = {}; m_NarrowClaims = {} end)
	Events:Subscribe('RMCommander:LogisticsResult', self, self.OnLogisticsResult)
	Events:Subscribe('RMCommander:VehicleSquadResult', self, self.OnVehicleSquadResult)
	-- a human squad leader's marker (RealityMod's SL markers and TacRose): the squad's bots carry it out
	Events:Subscribe('RMCommander:SLOrder', self, self.OnSLOrder)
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

-- ─── human squad leaders ────────────────────────────────────────────────────
--
-- A squad whose engine squad leader is a human is led by that human (the squad-tactics research, step 3): the
-- commander AI leaves it alone, no bot is ever promoted over the human, and the bots carry out the human's SL
-- marker (RealityMod's MarkerType): Attack = assault there firing on the move, Move/Observe/Defend = go there and
-- hold, spread around the marker. No marker: the bots follow the human. In contact the drill runs as for a bot
-- squad, with the bot nearest the human leading the base of fire.
local SL_KINDS = { [1] = 'attack', [2] = 'observe', [3] = 'move', [4] = 'defend' }
local SL_ARRIVE = 4.0     -- metres from its spot: arrived, holds
local SL_SPREAD = 5.0     -- metres between the bots around the marker
local SL_REISSUE = 15.0   -- seconds before a walk that went nowhere (a contact, a reroute) is issued again

---The squad's human squad leader, or nil.
local function _HumanLeader(p_Team, p_Squad)
	for _, l_Player in pairs(PlayerManager:GetPlayers()) do
		if l_Player.teamId == p_Team and l_Player.squadId == p_Squad and l_Player.isSquadLeader
			and not m_Utilities:isBot(l_Player) then
			return l_Player
		end
	end
	return nil
end

---Is a squad led by a human squad leader? (CommanderAI leaves such squads alone.)
function SquadLeaderAI:IsHumanLed(p_Team, p_Squad)
	local s_Team = math.tointeger(tonumber(p_Team) or 0) or 0
	local s_Squad = math.tointeger(tonumber(p_Squad) or 0) or 0
	return s_Squad ~= 0 and _HumanLeader(s_Team, s_Squad) ~= nil
end

---The ground under a map position (markers carry x and z only).
local function _Ground(p_X, p_Z, p_Near)
	local s_Ok, s_Hits = pcall(function()
		return RaycastManager:CollisionRaycast(Vec3(p_X, 500.0, p_Z), Vec3(p_X, -50.0, p_Z), 1, 0,
			RayCastFlags.DontCheckWater | RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll)
	end)
	if s_Ok and s_Hits ~= nil and #s_Hits > 0 and s_Hits[1].position ~= nil then return s_Hits[1].position.y end
	return p_Near or 0.0
end

---RealityMod: a squad leader set (marker type 1-6) or deleted (0) the squad's marker. RealityMod sends a marker
---twice; the same marker again changes nothing.
function SquadLeaderAI:OnSLOrder(p_Team, p_Squad, p_MarkerType, p_X, p_Z, p_PlayerId)
	local s_Team = math.tointeger(tonumber(p_Team) or 0) or 0
	local s_Squad = math.tointeger(tonumber(p_Squad) or 0) or 0
	local s_Kind = SL_KINDS[math.tointeger(tonumber(p_MarkerType) or 0) or 0]
	local s_State = _State(self, s_Team, s_Squad)
	local s_Old = s_State.SLOrder
	if s_Kind == nil then
		if s_Old ~= nil then
			s_State.SLOrder = nil
			s_State.SLSeq = (s_State.SLSeq or 0) + 1
			m_Logger:Write(string.format('squad %d/%d: SL marker removed, bots follow the squad leader', s_Team, s_Squad))
		end
		return
	end
	local s_X, s_Z = tonumber(p_X) or 0, tonumber(p_Z) or 0
	if s_Old ~= nil and s_Old.Kind == s_Kind and math.abs(s_Old.Pos.x - s_X) < 1.0 and math.abs(s_Old.Pos.z - s_Z) < 1.0 then return end
	local s_Human = _HumanLeader(s_Team, s_Squad)
	local s_Near = s_Human and s_Human.soldier and s_Human.soldier.worldTransform.trans.y or nil
	s_State.SLSeq = (s_State.SLSeq or 0) + 1
	s_State.SLOrder = { Kind = s_Kind, Pos = Vec3(s_X, _Ground(s_X, s_Z, s_Near), s_Z), Seq = s_State.SLSeq }
	m_Logger:Write(string.format('squad %d/%d: SL order %s at (%.0f, %.0f)', s_Team, s_Squad, s_Kind, s_X, s_Z))
	Events:Dispatch('RMCommander:SquadReport', s_Team, s_Squad, 'sl-order', s_Kind .. ', moving', s_X, s_State.SLOrder.Pos.y, s_Z)
end

---Route costs around transports left stuck (wrecks): mesh point index -> extra metres. Wrecks that are gone or
---were moved are forgotten here.
---@param p_Mesh table the vehicle mesh
---@return table<integer, number>|nil
function SquadLeaderAI:WreckDanger(p_Mesh)
	local s_Danger, s_Any = {}, false
	for l_Id, l_Wreck in pairs(m_Wrecks) do
		local s_Ok, s_Pos = pcall(function() return ControllableEntity(l_Wreck.Entity).transform.trans end)
		if not s_Ok or s_Pos == nil or s_Pos:Distance(l_Wreck.Pos) > WRECK_MOVED then
			m_Wrecks[l_Id] = nil
		else
			for _, l_Index in ipairs(require('NavZones'):PointsAround(p_Mesh, l_Wreck.Pos, WRECK_RADIUS) or {}) do
				s_Danger[l_Index] = (s_Danger[l_Index] or 0) + WRECK_COST
				s_Any = true
			end
		end
	end
	return s_Any and s_Danger or nil
end

---The commander's objective for a squad: { kind = attack|defend|move|hold|fob|regroup, x, y, z, ref, orderId }
function SquadLeaderAI:SetObjective(p_Team, p_Squad, p_Objective)
	local s_State = _State(self, p_Team, p_Squad)
	local s_Old = s_State.Objective
	local s_Same = s_Old ~= nil and p_Objective ~= nil and s_Old.kind == p_Objective.kind
		and math.abs(s_Old.x - p_Objective.x) < 3 and math.abs(s_Old.z - p_Objective.z) < 3
	s_State.Objective = p_Objective
	s_State.OrderId = p_Objective and p_Objective.orderId or s_State.OrderId
	if p_Objective ~= nil and p_Objective.armour ~= nil then
		if s_State.Armour == nil or s_State.Armour.Name ~= p_Objective.armour then
			s_State.Armour = { Name = p_Objective.armour, Claimed = false, ClaimedAt = -1000.0, KitAt = {}, Reroutes = 0 }
		end
	elseif s_State.Armour ~= nil then
		-- infantry again: hand the key back (RM resets the squad type and the kit reservations with it)
		local s_LeaderBot = s_State.LeaderId and m_BotManager:GetBotById(s_State.LeaderId) or nil
		if s_LeaderBot ~= nil and s_LeaderBot.m_Player ~= nil then Events:Dispatch('RMCommander:ReleaseVehicle', s_LeaderBot.m_Player.id) end
		s_State.Armour = nil
		if s_State.Ride ~= nil and s_State.Ride.Armour then s_State.Ride.Stage = 'dismount' end
	end
	if not s_Same then
		if s_State.Ride ~= nil then
			if s_State.Ride.Armour and p_Objective ~= nil and p_Objective.armour ~= nil then
				-- a new target for a mounted crew: route again from where it stands
				s_State.Ride.Stage = 'reroute'
			else
				s_State.Ride.Stage = 'dismount'
			end
		end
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
	self:_ReleaseRide(s_State)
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
	local s_State = self.m_Squads[_Key(s_Player.teamId, s_Player.squadId)]
	if s_State ~= nil and s_State.Objective ~= nil and s_State.Objective.armour ~= nil then return ARMOUR_KIT end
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

---RealityMod's answer to a key claim, a key release or a live kit change (CommanderVehicleSquads).
function SquadLeaderAI:OnVehicleSquadResult(p_PlayerId, p_What, p_Ok, p_Text)
	local s_Id = math.tointeger(tonumber(p_PlayerId) or -1) or -1
	local s_Bot = m_BotManager:GetBotById(s_Id)
	if s_Bot == nil or s_Bot.m_Player == nil then return end
	local s_State = self.m_Squads[_Key(s_Bot.m_Player.teamId, s_Bot.m_Player.squadId)]
	if p_What == 'claim' then
		if s_State ~= nil and s_State.Armour ~= nil then
			s_State.Armour.Claimed = p_Ok and true or false
			s_State.Armour.ClaimText = tostring(p_Text)
		end
		m_Logger:Write(string.format('armour claim by %s: %s %s', s_Bot.m_Player.name, p_Ok and 'ok' or 'no', tostring(p_Text)))
	elseif p_What == 'kit' then
		if not p_Ok then m_Logger:Write(string.format('kit change for %s refused: %s', s_Bot.m_Player.name, tostring(p_Text))) end
	elseif p_What == 'release' then
		m_Logger:Write(string.format('armour release by %s: %s %s', s_Bot.m_Player.name, p_Ok and 'ok' or 'no', tostring(p_Text)))
	end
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

---The leader's heading on the move (towards its next way-point, else where it looks), as a unit vector.
local function _Heading(p_Leader)
	local s_Pos = _Pos(p_Leader)
	local s_Next = p_Leader._FollowWayPoints and p_Leader._FollowWayPoints[1]
	local s_Dx, s_Dz = 0.0, 0.0
	if s_Next ~= nil and s_Next.Position ~= nil then
		s_Dx, s_Dz = s_Next.Position.x - s_Pos.x, s_Next.Position.z - s_Pos.z
	end
	if s_Dx * s_Dx + s_Dz * s_Dz < 1.0 then
		local s_Forward = p_Leader.m_Player.soldier.worldTransform.forward
		s_Dx, s_Dz = s_Forward.x, s_Forward.z
	end
	local s_Len = math.max(0.001, math.sqrt(s_Dx * s_Dx + s_Dz * s_Dz))
	return s_Dx / s_Len, s_Dz / s_Len
end

---A formation slot (side, back) behind the leader in metres -> world position at the leader's height.
local function _Slot(p_Leader, p_Index)
	local s_Slot = FORMATION_SLOTS[((p_Index - 1) % #FORMATION_SLOTS) + 1]
	local s_Hx, s_Hz = _Heading(p_Leader)
	local s_Pos = _Pos(p_Leader)
	-- right of the heading is (hz, -hx)
	return Vec3(s_Pos.x + s_Hz * s_Slot[1] - s_Hx * s_Slot[2], s_Pos.y, s_Pos.z - s_Hx * s_Slot[1] - s_Hz * s_Slot[2])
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

-- ─── contact drill ──────────────────────────────────────────────────────────
--
-- A squad in contact fights as a squad, not as four bots: the leader and the automatic rifleman are the base
-- of fire (they take cover facing the enemy and keep firing - at the enemy, or for a few seconds at the spot it
-- vanished into), the rest are the manoeuvre element (they go round the enemy's side and assault it from there).
-- fun-bots does the shooting itself (StateAttacking: aim, bursts, strafing); this decides who stands where.
-- Contact = a member has a target (fun-bots' sight checks) within CONTACT_RANGE; it ends CONTACT_MEMORY after
-- the last sighting, then the squad forms up on the leader again and the objective goes on.

---Is there a waist-high obstacle between p_Point and p_Enemy (a ray at 0.8 m blocked) that a standing soldier
---still shoots over (a ray at 1.6 m clear)? Two raycasts.
local function _IsCoverAgainst(p_Point, p_Enemy)
	-- distinct bits, so a sum is the same as the OR (and luajit can parse the file for a syntax check)
	local s_Flags = RayCastFlags.DontCheckCharacter + RayCastFlags.DontCheckRagdoll + RayCastFlags.DontCheckWater
		+ RayCastFlags.DontCheckPhantoms
	---@cast s_Flags RayCastFlags
	local s_Dir = (p_Enemy - p_Point)
	s_Dir.y = 0
	local s_Length = math.max(1.0, math.sqrt(s_Dir.x * s_Dir.x + s_Dir.z * s_Dir.z))
	local s_Step = Vec3(s_Dir.x / s_Length * 4.0, 0, s_Dir.z / s_Length * 4.0) -- the obstacle is within 4 m
	local s_Low = RaycastManager:CollisionRaycast(p_Point + Vec3(0, 0.8, 0), p_Point + s_Step + Vec3(0, 0.8, 0), 1, 0, s_Flags)
	if s_Low == nil or s_Low[1] == nil then return false end
	local s_High = RaycastManager:CollisionRaycast(p_Point + Vec3(0, 1.6, 0), p_Point + s_Step + Vec3(0, 1.6, 0), 1, 0, s_Flags)
	return s_High == nil or s_High[1] == nil
end

---The enemies the squad sees right now: positions, and the players (for suppression).
local function _Sightings(p_Team, p_Alive)
	local s_Positions, s_Players = {}, {}
	for _, l_Bot in ipairs(p_Alive) do
		local s_Target = l_Bot._ShootPlayer
		if s_Target ~= nil and s_Target.soldier ~= nil and s_Target.teamId ~= p_Team then
			local s_Pos = s_Target.soldier.worldTransform.trans
			if _Pos(l_Bot):Distance(s_Pos) <= CONTACT_RANGE then
				s_Positions[#s_Positions + 1] = s_Pos:Clone()
				s_Players[s_Target.id] = s_Target
			end
		end
	end
	return s_Positions, s_Players
end

local function _Centroid(p_Positions)
	local s_X, s_Y, s_Z = 0, 0, 0
	for _, l_Pos in ipairs(p_Positions) do s_X, s_Y, s_Z = s_X + l_Pos.x, s_Y + l_Pos.y, s_Z + l_Pos.z end
	local s_N = math.max(1, #p_Positions)
	return Vec3(s_X / s_N, s_Y / s_N, s_Z / s_N)
end

---A cover point for p_Bot against p_Enemy: the closest mesh point within COVER_SEARCH with cover that a raycast
---confirms, at most p_Budget raycast pairs. nil = stay where you are.
-- cover spots taken, so two soldiers do not pick the same one: point index -> { Bot = id, Until = time }
local m_CoverTaken = {}
local COVER_HOLD = 20.0

---Cover from the enemy: mesh points within COVER_SEARCH, not beyond the enemy, scored Killzone-style (the
---squad-tactics research, finding 2): covered FROM the enemy's direction by the bake's directional masks (high
---cover best, low cover next, the old count only as a tiebreak), then distance; a spot another soldier holds is
---skipped. On a bake without masks the count decides as before. Returns the position and whether it is low cover
---(the soldier crouches behind it).
local function _CoverFor(p_Bot, p_Enemy, p_Budget, p_Now)
	local s_NavZones = require('NavZones')
	local s_Mesh = s_NavZones:GetMesh()
	if s_Mesh == nil or s_Mesh.Grid == nil then return nil, p_Budget end
	local s_Here = p_Bot._Probe or _Pos(p_Bot)
	local s_Id = p_Bot.m_Player and p_Bot.m_Player.id
	local s_Now = p_Now or 0
	local s_Best, s_BestScore, s_BestLow = nil, -math.huge, false
	for _, l_Index in ipairs(s_NavZones:PointsAround(s_Mesh, s_Here, COVER_SEARCH)) do
		local s_Point = s_Mesh.Points[l_Index]
		local s_Taken = m_CoverTaken[l_Index]
		local s_Free = s_Taken == nil or s_Taken.Bot == s_Id or s_Taken.Until < s_Now
		local s_Masked = ((s_Point and s_Point.CoverLow) or 0) | ((s_Point and s_Point.CoverHigh) or 0)
		if s_Point ~= nil and s_Free and (s_Masked ~= 0 or (s_Point.Cover or 0) > 0) and math.abs(s_Point.Position.y - s_Here.y) < 3.0 then
			local s_D = _Flat(s_Here, s_Point.Position)
			-- not beyond the enemy, not farther from it than we are plus a little
			if s_D <= COVER_SEARCH and _Flat(s_Point.Position, p_Enemy) <= _Flat(s_Here, p_Enemy) + 6.0 and _Flat(s_Point.Position, p_Enemy) > 6.0 then
				local s_High = s_NavZones.CoveredFrom and s_NavZones:CoveredFrom(s_Point, p_Enemy, true) or false
				local s_Low = not s_High and s_NavZones.CoveredFrom and s_NavZones:CoveredFrom(s_Point, p_Enemy, false) or false
				local s_Score = (s_High and 40 or (s_Low and 25 or 0)) + (s_Point.Cover or 0) * 1.0 - s_D * 1.5
				if s_Masked ~= 0 and not s_High and not s_Low then s_Score = s_Score - 30 end -- its walls face the wrong way
				if s_Score > s_BestScore then s_Best, s_BestScore, s_BestLow = l_Index, s_Score, s_Low end
			end
		end
	end
	-- No raycast confirmation: the bake's cover is the evidence (verified per level by NavZones' cover check).
	-- Two raycasts per candidate per bot per contact preceded an engine deadlock.
	if s_Best == nil then return nil, p_Budget end
	if s_Id ~= nil then m_CoverTaken[s_Best] = { Bot = s_Id, Until = s_Now + COVER_HOLD } end
	return s_Mesh.Points[s_Best].Position, p_Budget, s_BestLow
end

---The next bound toward the enemy: a cover point (covered from the enemy) around a spot BOUND_STEP closer, never
---closer than 60% of FLANK_RANGE. Without cover there, the mesh point at that spot. Returns the point, the ray budget
---and whether it is low cover.
local function _BoundPoint(p_Lead, p_Enemy, p_Budget, p_Now)
	local s_NavZones = require('NavZones')
	local s_Mesh = s_NavZones:GetMesh()
	if s_Mesh == nil then return nil, p_Budget end
	local s_From = _Pos(p_Lead)
	local s_Dx, s_Dz = p_Enemy.x - s_From.x, p_Enemy.z - s_From.z
	local s_Len = math.max(1.0, math.sqrt(s_Dx * s_Dx + s_Dz * s_Dz))
	local s_Step = math.min(BOUND_STEP, math.max(0.0, s_Len - FLANK_RANGE * 0.6))
	if s_Step < 5.0 then return nil, p_Budget end
	local s_Ahead = Vec3(s_From.x + s_Dx / s_Len * s_Step, s_From.y, s_From.z + s_Dz / s_Len * s_Step)
	local s_Closest = s_NavZones:Closest(s_Mesh, s_Ahead)
	if s_Closest == nil or _Flat(s_Mesh.Points[s_Closest].Position, s_Ahead) > 12.0 then return nil, p_Budget end
	local s_Probe = s_Mesh.Points[s_Closest].Position
	local s_Point, s_Budget, s_Low = _CoverFor({ _Probe = s_Probe, m_Player = p_Lead.m_Player }, p_Enemy, p_Budget, p_Now)
	if s_Point == nil then return s_Probe:Clone(), s_Budget, false end
	return s_Point, s_Budget, s_Low
end

---A point beside the enemy for the flank: FLANK_OFFSET to the side (the side with a mesh point).
local function _FlankPoint(p_From, p_Enemy)
	local s_Mesh = require('NavZones'):GetMesh()
	local s_Dx, s_Dz = p_Enemy.x - p_From.x, p_Enemy.z - p_From.z
	local s_Len = math.max(1.0, math.sqrt(s_Dx * s_Dx + s_Dz * s_Dz))
	s_Dx, s_Dz = s_Dx / s_Len, s_Dz / s_Len
	local s_Sides = MathUtils:GetRandomInt(0, 1) == 1 and { 1, -1 } or { -1, 1 }
	for _, l_Side in ipairs(s_Sides) do
		local s_Point = Vec3(p_Enemy.x - s_Dz * FLANK_OFFSET * l_Side, p_Enemy.y, p_Enemy.z + s_Dx * FLANK_OFFSET * l_Side)
		if s_Mesh == nil then return s_Point end
		local s_Closest = require('NavZones'):Closest(s_Mesh, s_Point)
		if s_Closest ~= nil and _Flat(s_Mesh.Points[s_Closest].Position, s_Point) < 12.0 then
			return s_Mesh.Points[s_Closest].Position:Clone()
		end
	end
	return nil
end

---Runs the contact drill when the squad is in contact. true = the drill owns the squad this tick.
---One line per contact, for the round report (the research's step 1: measure every contact before any tactic
---changes, so each change can be compared): outcome (over, timeout, taken, wiped), duration, members at start and
---end, distinct enemies seen and how many of them are dead now, time until the first base-of-fire member stood at
---its cover point, covering-fire bursts, and how far the flank got (none, flank, assault, taken).
function SquadLeaderAI:_ContactReport(p_State, p_Contact, p_EndAlive, p_Now, p_Outcome)
	local s_R = p_Contact.Report
	if s_R == nil then return end
	local s_Seen, s_Dead = 0, 0
	for _, l_Player in pairs(s_R.Seen) do
		s_Seen = s_Seen + 1
		local s_Ok, s_Alive = pcall(function() return l_Player.soldier ~= nil end)
		if s_Ok and not s_Alive then s_Dead = s_Dead + 1 end
	end
	-- how close the flank lead got to its flank point (attempt 41: 27 of 32 flanks never left the 'flank' stage)
	local s_Flank = p_Contact.Flank or {}
	local s_Bounds = (s_R.Bounds or 0) > 0 and string.format(', bounds %d', s_R.Bounds) or ''
	if (s_R.Fighting or 0) > 0 then s_Bounds = s_Bounds .. string.format(', fought from position %d', s_R.Fighting) end
	if s_R.CoverPick ~= nil then s_Bounds = s_Bounds .. string.format(', cover pick %.0f m at %.1f s', s_R.CoverPick, s_R.CoverPickAt or 0) end
	local s_FlankLeft = s_Flank.Best and string.format(', flank point closest %.0f m (replans %d)', s_Flank.Best, s_Flank.Replans or 0) or ''
	m_Logger:Write(string.format('CONTACT REPORT team %d squad %d: outcome %s, %d s, members %d -> %d (lost %d), enemies seen %d, dead now %d, first in cover %s, bursts %d, flank %s%s',
		p_State.Team, p_State.Squad, p_Outcome, math.floor(p_Now - p_Contact.Since), s_R.Start, p_EndAlive, math.max(0, s_R.Start - p_EndAlive),
		s_Seen, s_Dead, s_R.CoverFirst and string.format('%.1f s', s_R.CoverFirst) or '-', s_R.Bursts, s_R.FlankReached, s_FlankLeft .. s_Bounds))
end

function SquadLeaderAI:_Contact(p_State, p_Leader, p_Alive, p_Now)
	local s_Positions, s_Players = _Sightings(p_State.Team, p_Alive)
	local s_Contact = p_State.Contact
	-- next to the objective the fight IS the objective: the engage ring and fun-bots' own attacking do it
	if s_Contact == nil and p_State.Objective ~= nil
		and _Flat(_Pos(p_Leader), Vec3(p_State.Objective.x, p_State.Objective.y, p_State.Objective.z)) < CONTACT_NEAR_OBJECTIVE then
		return false
	end
	if #s_Positions > 0 and s_Contact == nil and p_Now < (p_State.ContactCooldown or 0) then
		return false
	end
	-- a contact that lasted CONTACT_MAX ends as if the enemy were gone: the squad pushes on (a flank that is
	-- still getting closer to its point earns up to half as much again)
	local s_Limit = CONTACT_MAX
	if s_Contact ~= nil and s_Contact.Flank ~= nil and s_Contact.Flank.Progressing then s_Limit = CONTACT_MAX * 1.5 end
	if s_Contact ~= nil and p_Now - s_Contact.Since > s_Limit and s_Contact.FallBack == nil then
		s_Positions = {}
		s_Contact.LastSeen = -1e9
		s_Contact.TimedOut = true
	end
	-- a fall back is over when everyone is back or its time is up: the contact ends there, the squad regroups
	if s_Contact ~= nil and s_Contact.FallBack ~= nil and (s_Contact.FallBack.Done or p_Now - s_Contact.FallBack.At > FALL_BACK_TIME) then
		s_Positions = {}
		s_Contact.LastSeen = -1e9
	end
	if #s_Positions > 0 then
		local s_Enemy = _Centroid(s_Positions)
		if s_Contact == nil then
			s_Contact = { Since = p_Now, Roles = {}, Cover = {}, Flank = {}, Suppress = {},
				Report = { Start = #p_Alive, Seen = {}, Bursts = 0, CoverFirst = nil, FlankReached = 'none' } }
			p_State.Contact = s_Contact
			m_Logger:Write(string.format('squad %d/%d: CONTACT %d enemies at (%d, %d), %d of us', p_State.Team, p_State.Squad,
				#s_Positions, math.floor(s_Enemy.x), math.floor(s_Enemy.z), #p_Alive))
			Events:Dispatch('RMCommander:SquadReport', p_State.Team, p_State.Squad, 'contact',
				string.format('contact, %d enemies', #s_Positions), s_Enemy.x, s_Enemy.y, s_Enemy.z)
		end
		s_Contact.Enemy = s_Enemy
		s_Contact.Players = s_Players
		s_Contact.LastSeen = p_Now
		if s_Contact.Report ~= nil then
			for l_Id, l_Player in pairs(s_Players) do s_Contact.Report.Seen[l_Id] = l_Player end
		end
	elseif s_Contact == nil then
		return false
	elseif p_Now - s_Contact.LastSeen > CONTACT_MEMORY then
		-- over: everybody back to the leader, then on with the objective
		m_Logger:Write(string.format('squad %d/%d: contact %s after %d s, pushing on', p_State.Team, p_State.Squad,
			s_Contact.FallBack and 'fell back' or (s_Contact.TimedOut and 'held too long' or 'over'), math.floor(p_Now - s_Contact.Since)))
		self:_ContactReport(p_State, s_Contact, #p_Alive, p_Now,
			(s_Contact.Flank and s_Contact.Flank.Stage == 'done') and 'taken' or (s_Contact.FallBack and 'fellback' or (s_Contact.TimedOut and 'timeout' or 'over')))
		Events:Dispatch('RMCommander:SquadReport', p_State.Team, p_State.Squad, 'clear',
			s_Contact.TimedOut and 'pushing through' or 'contact over, moving on', 0, 0, 0)
		for _, l_Bot in ipairs(p_Alive) do
			if l_Bot ~= p_Leader then _Unfollow(p_State, l_Bot) end
			if l_Bot._ShootPlayer == nil then pcall(function() l_Bot:AbortAttack() end) end
		end
		p_State.Contact = nil
		p_State.ContactCooldown = p_Now + CONTACT_COOLDOWN
		p_State.Placed = {}
		p_State.MovedAt = nil
		if p_State.Phase == 'move' or p_State.Phase == 'engage' then
			p_State.Phase = 'gather'
			p_State.GatherSince = p_Now
		end
		return false
	end

	local s_Enemy = s_Contact.Enemy
	local s_Care = p_State.Care
	-- the A/B control: the contact is tracked and reported, the squad does no drill (fun-bots fights on its own)
	local s_DrillTeam = Registry ~= nil and Registry.BOT ~= nil and Registry.BOT.CONTACT_DRILL_TEAM or 0
	if s_DrillTeam == -1 or (s_DrillTeam > 0 and s_DrillTeam ~= p_State.Team) then return false end
	-- fall back (the research's Fall back): the squad lost half its members or more and the enemies it sees still
	-- outnumber it. Everyone moves (firing, even when pinned) to cover FALL_BACK further from the enemy; the contact
	-- then ends and the squad regroups before its objective takes it forward again.
	local s_Report = s_Contact.Report
	if s_Contact.FallBack == nil and s_Report ~= nil and s_Report.Start >= 3 and (s_Report.Start - #p_Alive) * 2 >= s_Report.Start then
		local s_Enemies = 0
		for _, l_Player in pairs(s_Contact.Players or {}) do if l_Player.soldier ~= nil then s_Enemies = s_Enemies + 1 end end
		if s_Enemies >= #p_Alive then
			local s_From = _Pos(p_Leader)
			local s_Dx, s_Dz = s_From.x - s_Enemy.x, s_From.z - s_Enemy.z
			local s_Len = math.max(1.0, math.sqrt(s_Dx * s_Dx + s_Dz * s_Dz))
			local s_Back = Vec3(s_From.x + s_Dx / s_Len * FALL_BACK, s_From.y, s_From.z + s_Dz / s_Len * FALL_BACK)
			local s_Mesh = require('NavZones'):GetMesh()
			local s_Closest = s_Mesh and require('NavZones'):Closest(s_Mesh, s_Back) or nil
			if s_Closest ~= nil then s_Back = s_Mesh.Points[s_Closest].Position:Clone() end
			s_Contact.FallBack = { At = p_Now, Point = s_Back, Issued = {} }
			m_Logger:Write(string.format('squad %d/%d: falling back, %d of %d left against %d', p_State.Team, p_State.Squad, #p_Alive, s_Report.Start, s_Enemies))
			Events:Dispatch('RMCommander:SquadReport', p_State.Team, p_State.Squad, 'fallback', 'falling back', s_Back.x, s_Back.y, s_Back.z)
		end
	end
	if s_Contact.FallBack ~= nil then
		local s_FallBack = s_Contact.FallBack
		local s_Budget = RAYS_PER_TICK
		local s_Back = true
		for _, l_Bot in ipairs(p_Alive) do
			local s_Id = l_Bot.m_Player.id
			local s_Spot = s_FallBack.Issued[s_Id]
			if s_Spot == nil then
				-- cover near the fall-back point, covered from the enemy; else the point itself
				local s_Point
				s_Point, s_Budget = _CoverFor({ _Probe = s_FallBack.Point, m_Player = l_Bot.m_Player }, s_Enemy, s_Budget, p_Now)
				s_Spot = s_Point or s_FallBack.Point
				s_FallBack.Issued[s_Id] = s_Spot
				_Unfollow(p_State, l_Bot)
				if not _Walk(l_Bot, 'cover', s_Spot) then _Hold(l_Bot, 'cover') end
			end
			if _Flat(_Pos(l_Bot), s_Spot) > 3.0 then s_Back = false end
		end
		s_FallBack.Done = s_Back
		return true
	end
	-- roles: leader and automatic rifleman = base of fire; the others = manoeuvre (with fewer than 3, all fire)
	local s_Fire, s_Move = {}, {}
	local s_LeaderPos = _Pos(p_Leader)
	for _, l_Bot in ipairs(p_Alive) do
		if l_Bot ~= p_Leader and _Flat(_Pos(l_Bot), s_LeaderPos) > CONTACT_JOIN then
			-- not with the squad (respawned at a main, fell far behind): to the leader, no role in this fight
			if l_Bot.m_ContactJoinAt == nil or p_Now - l_Bot.m_ContactJoinAt > 12.0 then
				l_Bot.m_ContactJoinAt = p_Now
				_Unfollow(p_State, l_Bot)
				_Walk(l_Bot, 'catchup', s_LeaderPos)
			end
		elseif not (s_Care and s_Care.Carer == l_Bot) then
			local s_Kit = _Kit(l_Bot):lower()
			if l_Bot == p_Leader or s_Kit:find('automatic') or #p_Alive < 3 then
				s_Fire[#s_Fire + 1] = l_Bot
			else
				s_Move[#s_Move + 1] = l_Bot
			end
		end
	end
	if #s_Move == 1 and #s_Fire > 2 then s_Move[2] = table.remove(s_Fire) end -- a pair flanks, never one alone

	local s_Budget = RAYS_PER_TICK
	for _, l_Bot in ipairs(s_Fire) do
		local s_Id = l_Bot.m_Player.id
		local s_Cover = s_Contact.Cover[s_Id]
		-- a base-of-fire member that is engaging and not suppressed keeps fighting where it stands: the drill A/B
		-- (attempts 65-70) had US squads seeing fewer enemies (median 3 vs 5) and killing fewer with the drill,
		-- because the cover move cost a winning line of fire. Not shooting, or under fire: to cover as before.
		local s_Winning = l_Bot._ShootPlayer ~= nil and (l_Bot.m_Suppression or 0) < COVER_SUPPRESSED
		if s_Winning and s_Cover == nil then
			s_Contact.Cover[s_Id] = { At = p_Now, Point = nil, Fighting = true }
			if s_Contact.Report ~= nil then s_Contact.Report.Fighting = (s_Contact.Report.Fighting or 0) + 1 end
		elseif not s_Winning and (s_Cover == nil or p_Now - s_Cover.At > COVER_RECHECK or s_Cover.Fighting) then
			local s_Point, s_Low
			s_Point, s_Budget, s_Low = _CoverFor(l_Bot, s_Enemy, s_Budget, p_Now)
			s_Contact.Cover[s_Id] = { At = p_Now, Point = s_Point }
			if s_Point ~= nil and s_Contact.Report ~= nil and s_Contact.Report.CoverPick == nil then
				s_Contact.Report.CoverPick = _Flat(_Pos(l_Bot), s_Point)
				s_Contact.Report.CoverPickAt = p_Now - s_Contact.Since
			end
			_Unfollow(p_State, l_Bot)
			if s_Point ~= nil and _Flat(_Pos(l_Bot), s_Point) > 1.5 then
				if not _Walk(l_Bot, 'cover', s_Point) then _Hold(l_Bot, 'cover')
				elseif s_Low then
					-- low cover hides a crouching soldier only: the last stretch into it crouched
					local s_Route = l_Bot._FollowWayPoints
					if s_Route ~= nil and #s_Route > 0 then s_Route[#s_Route].SpeedMode = BotMoveSpeeds.SlowCrouch end
				end
			else
				_Hold(l_Bot, 'cover')
			end
		end
		local s_Now_Cover = s_Contact.Cover[s_Id]
		if s_Contact.Report ~= nil and s_Contact.Report.CoverFirst == nil and s_Now_Cover ~= nil and s_Now_Cover.Point ~= nil
			and _Flat(_Pos(l_Bot), s_Now_Cover.Point) <= 2.0 then
			s_Contact.Report.CoverFirst = p_Now - s_Contact.Since
		end
		-- covering fire: lost the target, keep the enemy's last known position under fire for a burst
		if l_Bot._ShootPlayer == nil then
			local s_Burst = s_Contact.Suppress[s_Id]
			if s_Burst == nil then
				for _, l_Player in pairs(s_Contact.Players or {}) do
					if l_Player.soldier ~= nil and l_Bot:ShootAt(l_Player, true) then
						s_Contact.Suppress[s_Id] = p_Now
						if s_Contact.Report ~= nil then s_Contact.Report.Bursts = s_Contact.Report.Bursts + 1 end
						break
					end
				end
			elseif p_Now - s_Burst > SUPPRESS_BURST then
				l_Bot:AbortAttack()
				s_Contact.Suppress[s_Id] = nil
			end
		else
			s_Contact.Suppress[s_Id] = nil
		end
	end

	-- the manoeuvre element: first to a point beside the enemy, then onto it; the second follows the first
	local s_Lead = s_Move[1]
	if s_Lead ~= nil then
		local s_Flank = s_Contact.Flank
		-- a new flank point only at the start, or when the enemy moved a good way (not every few seconds: the pair
		-- never got anywhere), or when the assault is done and the enemy is still there
		local s_Replan = s_Flank.Point == nil
			or (s_Flank.Enemy ~= nil and _Flat(s_Flank.Enemy, s_Enemy) > 30.0 and p_Now - (s_Flank.At or 0) > 10.0)
			or (s_Flank.Stage == 'assault' and p_Now - (s_Flank.At or 0) > 40.0)
		local s_Far = _Flat(_Pos(s_Lead), s_Enemy) > FLANK_RANGE
		if (s_Replan and s_Far) or (s_Flank.Stage == 'bound' and (_Flat(_Pos(s_Lead), s_Flank.Point) < 3.0 or p_Now - s_Flank.At > BOUND_TIME)) then
			-- Advance-Cover: the pair bounds to cover closer to the enemy while the base of fire covers it; in range, flank
			local s_Point, s_Low
			if s_Far then s_Point, s_Budget, s_Low = _BoundPoint(s_Lead, s_Enemy, s_Budget, p_Now) end
			if s_Flank.Stage == 'bound' and s_Flank.Point ~= nil and _Flat(_Pos(s_Lead), s_Flank.Point) < 3.0 then
				s_Flank.Progressing = true
				if s_Contact.Report ~= nil then s_Contact.Report.Bounds = (s_Contact.Report.Bounds or 0) + 1 end
			end
			if s_Point ~= nil then
				s_Flank.Point = s_Point
				s_Flank.Stage = 'bound'
				s_Flank.Enemy = s_Enemy:Clone()
				s_Flank.At = p_Now
				if s_Contact.Report ~= nil and s_Contact.Report.FlankReached == 'none' then s_Contact.Report.FlankReached = 'bound' end
				_Unfollow(p_State, s_Lead)
				if not _Walk(s_Lead, 'moveup', s_Point) then s_Flank.Point = nil
				elseif s_Low then
					local s_Route = s_Lead._FollowWayPoints
					if s_Route ~= nil and #s_Route > 0 then s_Route[#s_Route].SpeedMode = BotMoveSpeeds.SlowCrouch end
				end
			else
				s_Flank.Point = nil -- in range (or no bound possible): flank next tick
				s_Flank.Stage = nil
			end
		elseif s_Flank.Stage == 'bound' then
			-- bounding: nothing to do until the bound is reached or its time is up
		elseif s_Replan then
			s_Flank.Point = _FlankPoint(_Pos(s_Lead), s_Enemy)
			s_Flank.Enemy = s_Enemy:Clone()
			s_Flank.At = p_Now
			s_Flank.Stage = 'flank'
			s_Flank.Replans = (s_Flank.Replans or 0) + 1
			s_Flank.Best = nil
			if s_Contact.Report ~= nil and s_Contact.Report.FlankReached == 'none' then s_Contact.Report.FlankReached = 'flank' end
			_Unfollow(p_State, s_Lead)
			if s_Flank.Point == nil or not _Walk(s_Lead, 'flank', s_Flank.Point) then
				s_Flank.Stage = 'assault'
				_Walk(s_Lead, 'assault', s_Enemy)
			end
		elseif s_Flank.Stage == 'flank' and _Flat(_Pos(s_Lead), s_Flank.Point) >= 6.0 then
			local s_D = _Flat(_Pos(s_Lead), s_Flank.Point)
			s_Flank.Progressing = s_Flank.Best == nil or s_D < s_Flank.Best - 2.0
			if s_Flank.Best == nil or s_D < s_Flank.Best then s_Flank.Best = s_D end
		elseif s_Flank.Stage == 'flank' and _Flat(_Pos(s_Lead), s_Flank.Point) < 6.0 then
			s_Flank.Stage = 'assault'
			if s_Contact.Report ~= nil then s_Contact.Report.FlankReached = 'assault' end
			_Walk(s_Lead, 'assault', s_Enemy)
			m_Logger:Write(string.format('squad %d/%d: %s assaults from the flank', p_State.Team, p_State.Squad, s_Lead.m_Player.name))
		elseif s_Flank.Stage == 'assault' and _Flat(_Pos(s_Lead), s_Enemy) < 10.0 then
			-- the assault is on the position: the base of fire moves up, the contact is over next tick
			s_Flank.Stage = 'done'
			if s_Contact.Report ~= nil then s_Contact.Report.FlankReached = 'taken' end
			for _, l_Bot in ipairs(s_Fire) do _Walk(l_Bot, 'moveup', s_Enemy) end
			s_Contact.Since = p_Now - CONTACT_MAX - 1.0
			m_Logger:Write(string.format('squad %d/%d: position taken, moving up', p_State.Team, p_State.Squad))
		end
		for l_Index = 2, #s_Move do
			_Follow(self, p_State, s_Move[l_Index], s_Lead)
		end
	end
	return true
end

-- ─── vehicles ───────────────────────────────────────────────────────────────
--
-- A long way to the objective and a transport standing near the squad: the leader drives, the squad rides,
-- everybody gets out where the drivable ground ends (the route's reach) and the foot drill goes on. Driving = the executor's
-- route over the vehicle mesh, followed by fun-bots' remote drive (VehicleMovement:_UpdateRemoteDrive).

---@type Vehicles
local m_Vehicles = require('Vehicles')

---Infantry squads ride transports only. RealityMod reserves armour (IFV, tank, anti-air) for Crewman kits, so a
---rifle squad that climbs onto a LAV or a T-90 is thrown out again and never gets aboard (seen as "mounting took
---too long" at the armoured garage). The names are the blueprint names fun-bots reports (Vehicles/HumveeArmored/...).
local TRANSPORT_NAMES = { 'humvee', 'hmmwv', 'vodnik', 'gaz', 'truck', 'mtvr', 'ural', 'kamaz', 'technical', 'jeep', 'growler',
	'mrap', 'jackal', 'cougar', 'landrover', 'land_rover', 'wolf', 'dingo', 'eagle', 'iltis', 'vdv', 'pickup', 'skid', 'quad', 'ridgback' }
local function _IsTransportName(p_Name)
	if type(p_Name) ~= 'string' then return false end
	local s_Lower = p_Name:lower()
	for _, l_Pattern in ipairs(TRANSPORT_NAMES) do
		if s_Lower:find(l_Pattern, 1, true) then return true end
	end
	return false
end

---RealityMod's vehicles are not in fun-bots' vehicle table (its spawn handler drops them, GetVehicleByEntity is
---nil, so a bot could neither enter nor drive one). An unknown land vehicle with seats gets a generic transport
---entry, modelled on the Humvee's, the first time a squad looks at it.
local function _KnownOrGeneric(p_Entity)
	local s_Data = m_Vehicles:GetVehicleByEntity(p_Entity)
	if s_Data ~= nil then return s_Data end
	local s_Ok, s_Name = pcall(function() return m_Vehicles:GetVehicleNameOfEntity(p_Entity) end)
	if not s_Ok or s_Name == nil or s_Name == '' then return nil end
	local s_Lower = s_Name:lower()
	if s_Lower:find('heli') or s_Lower:find('jet') or s_Lower:find('plane') or s_Lower:find('chopper') or s_Lower:find('f35')
		or s_Lower:find('a10') or s_Lower:find('su25') or s_Lower:find('ka60') or s_Lower:find('mi28') or s_Lower:find('ah1')
		or s_Lower:find('uh1') or s_Lower:find('boat') or s_Lower:find('rhib') or s_Lower:find('static') or s_Lower:find('tow')
		or s_Lower:find('kornet') or s_Lower:find('mortar') or s_Lower:find('aa') then
		return nil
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
	return VehicleData[s_Name]
end

---One squad per vehicle: entity instanceId -> { Key = "team:squad", Until }. Four squads walked to the same
---Humvee and four leaders found its seat taken.
local m_VehicleClaims = {}
---Vehicles a squad gave up on (mount timeout, could not drive it): instanceId -> until. A Humvee left where
---the walk mesh does not reach drew the same squad back every 2 minutes for a 45 s wait (measured).
local m_VehicleAvoid = {}
-- Wrecks: transports a squad left as stuck. Attempt 59: five RU rides piled up at (-59,150,-270), each blocked by
-- the vehicles the earlier squads had abandoned there, and squads mounted those abandoned vehicles again once the
-- avoid time ran out. A wreck is not mounted while it stands within WRECK_MOVED of where it was left, and vehicle
-- routes pay WRECK_COST per mesh point within WRECK_RADIUS of it (NavZones:Route's danger), so they go round.
-- (m_Wrecks is declared at the top of the file: WreckDanger and Level:Destroy use it before this point)
local VEHICLE_AVOID = 420.0

---A transport the squad can take: the closest land vehicle within RIDE_VEHICLE_RANGE of the leader with a free
---driver seat and room for at least one more, not claimed by another squad, no enemy near it (at main it is ours).
local function _TransportNear(p_Team, p_Position, p_Key, p_Now)
	local s_Best, s_BestDistance = nil, RIDE_VEHICLE_RANGE
	local s_Iterator = EntityManager:GetIterator('ServerVehicleEntity')
	local s_Entity = s_Iterator:Next()
	while s_Entity ~= nil do
		local s_Ok, s_Distance, s_Controllable, s_Name = pcall(function()
			local s_C = ControllableEntity(s_Entity)
			return s_C.transform.trans:Distance(p_Position), s_C, m_Vehicles:GetVehicleNameOfEntity(s_C)
		end)
		if s_Ok and s_Distance < s_BestDistance and s_Controllable.entryCount >= 2 and _IsTransportName(s_Name) then
			local s_Claim = m_VehicleClaims[s_Controllable.instanceId]
			local s_Free = s_Claim == nil or s_Claim.Key == p_Key or s_Claim.Until < p_Now
			local s_Avoided = (m_VehicleAvoid[s_Controllable.instanceId] or 0) > p_Now
			local s_Wreck = m_Wrecks[s_Controllable.instanceId]
			if s_Wreck ~= nil then
				if s_Controllable.transform.trans:Distance(s_Wreck.Pos) > WRECK_MOVED then
					m_Wrecks[s_Controllable.instanceId] = nil -- somebody moved it: a vehicle again
				else
					s_Avoided = true
				end
			end
			if s_Free and not s_Avoided and s_Controllable:GetPlayerInEntry(0) == nil and _KnownOrGeneric(s_Controllable) ~= nil
				and not _EnemyNear(p_Team, s_Controllable.transform.trans, 80.0) then
				s_Best, s_BestDistance = s_Controllable, s_Distance
			end
		end
		s_Entity = s_Iterator:Next()
	end
	if s_Best ~= nil then m_VehicleClaims[s_Best.instanceId] = { Key = p_Key, Until = p_Now + 120.0 } end
	return s_Best
end

---RealityMod's name of a vehicle entity (VehicleEntityData.nameSid, what its keys and seat rules go by).
local function _RmName(p_Entity)
	local s_Ok, s_Name = pcall(function() return VehicleEntityData(p_Entity.data).nameSid end)
	if s_Ok and type(s_Name) == 'string' then return s_Name end
	return nil
end

---The crew's own vehicle: the closest live vehicle of that RM name anywhere on the level with a free driver
---seat, not claimed by another squad (a tank is not shared), no enemy near it.
local function _ArmourNear(p_Team, p_Position, p_Key, p_Now, p_Name)
	local s_Best, s_BestDistance = nil, 1e9
	local s_Iterator = EntityManager:GetIterator('ServerVehicleEntity')
	local s_Entity = s_Iterator:Next()
	while s_Entity ~= nil do
		local s_Ok, s_Distance, s_Controllable = pcall(function()
			local s_C = ControllableEntity(s_Entity)
			return s_C.transform.trans:Distance(p_Position), s_C
		end)
		if s_Ok and s_Distance < s_BestDistance and s_Controllable.entryCount >= 2 and _RmName(s_Controllable) == p_Name then
			local s_Claim = m_VehicleClaims[s_Controllable.instanceId]
			local s_Free = s_Claim == nil or s_Claim.Key == p_Key or s_Claim.Until < p_Now
			if s_Free and s_Controllable:GetPlayerInEntry(0) == nil and _KnownOrGeneric(s_Controllable) ~= nil
				and not _EnemyNear(p_Team, s_Controllable.transform.trans, 60.0) then
				s_Best, s_BestDistance = s_Controllable, s_Distance
			end
		end
		s_Entity = s_Iterator:Next()
	end
	if s_Best ~= nil then m_VehicleClaims[s_Best.instanceId] = { Key = p_Key, Until = p_Now + 600.0 } end
	return s_Best
end

---Cut a vehicle route short so it ends ARMOUR_STANDOFF (or p_Standoff) before the target: the points up to the
---first one inside the stand-off circle (at least the first point). Returns the points and the new reach.
local function _Standoff(p_Points, p_Target, p_Standoff)
	local s_Standoff = p_Standoff or ARMOUR_STANDOFF
	local s_Out = {}
	for l_Index, l_Point in ipairs(p_Points) do
		local s_Pos = l_Point.Position or l_Point
		local s_Dx, s_Dz = s_Pos.x - p_Target.x, s_Pos.z - p_Target.z
		if l_Index > 1 and math.sqrt(s_Dx * s_Dx + s_Dz * s_Dz) < s_Standoff then break end
		s_Out[#s_Out + 1] = l_Point
	end
	local s_Last = s_Out[#s_Out]
	return s_Out, s_Last and (s_Last.Position or s_Last) or nil
end

local function _ReleaseVehicle(p_Entity)
	local s_Ok, s_Id = pcall(function() return p_Entity.instanceId end)
	if s_Ok and s_Id ~= nil then m_VehicleClaims[s_Id] = nil end
end

local function _InVehicle(p_Bot, p_Entity)
	local s_Player = p_Bot and p_Bot.m_Player
	return s_Player ~= nil and s_Player.soldier ~= nil and s_Player.controlledControllable ~= nil
		and s_Player.controlledControllable ~= s_Player.soldier
		and (p_Entity == nil or s_Player.controlledControllable == p_Entity)
end

local function _Driver(p_Bot, p_Entity)
	return _InVehicle(p_Bot, p_Entity) and p_Bot.m_Player.controlledEntryId == 0
end

local function _RideCommand(p_Ride, p_Bot, p_Tag, p_Points)
	g_CommanderExecutor:CommandBot(p_Bot, p_Tag, p_Points)
	p_Ride.Commands[p_Bot.m_Player.id] = p_Bot._RemoteWalk
end

---Narrow passages for a riding squad: claims the narrow edge ahead, or parks the route while another vehicle holds
---it. true = waiting (the caller skips its stuck check).
function SquadLeaderAI:_NarrowPassage(p_State, p_Ride, p_Leader, p_Entity, p_VehiclePos, p_Now)
	local s_Ok, s_Me = pcall(function() return p_Entity.instanceId end)
	if not s_Ok or s_Me == nil then return false end
	local s_Points = p_Ride.Held or p_Leader._FollowWayPoints or {}
	local s_Ahead, s_Want = {}, nil
	for l_Index = 1, math.min(#s_Points, 16) do
		local s_Id = s_Points[l_Index].Narrow
		if s_Id ~= nil then
			s_Ahead[s_Id] = true
			if s_Want == nil and _Flat(p_VehiclePos, s_Points[l_Index].Position) < NARROW_CLAIM then s_Want = s_Id end
		end
	end
	-- release what is behind
	for l_Id, l_Claim in pairs(m_NarrowClaims) do
		if l_Claim.Vehicle == s_Me and not s_Ahead[l_Id] then m_NarrowClaims[l_Id] = nil end
	end
	if s_Want == nil then return false end
	local s_Claim = m_NarrowClaims[s_Want]
	if s_Claim == nil or s_Claim.Vehicle == s_Me or p_Now - s_Claim.At > NARROW_STALE then
		m_NarrowClaims[s_Want] = { Vehicle = s_Me, At = p_Now }
		if p_Ride.Held ~= nil then
			-- the passage is free: on with the parked route
			_RideCommand(p_Ride, p_Leader, 'ride', p_Ride.Held)
			m_Logger:Write(string.format('squad %d/%d: narrow passage %s free after %d s, driving on', p_State.Team, p_State.Squad,
				tostring(s_Want), math.floor(p_Now - (p_Ride.YieldSince or p_Now))))
			p_Ride.Held, p_Ride.YieldSince = nil, nil
			p_Ride.AnchorAt = p_Now
		end
		return false
	end
	-- another vehicle holds it: park the route and wait (not stuck), at most NARROW_WAIT
	if p_Ride.Held == nil then
		p_Ride.Held = p_Leader._FollowWayPoints or {}
		p_Ride.YieldSince = p_Now
		_RideCommand(p_Ride, p_Leader, 'wait', {})
		m_Logger:Write(string.format('squad %d/%d: narrow passage %s held by another vehicle, waiting', p_State.Team, p_State.Squad, tostring(s_Want)))
	end
	p_Ride.AnchorAt = p_Now
	if p_Now - p_Ride.YieldSince > NARROW_WAIT then
		m_Logger:Write(string.format('squad %d/%d: narrow passage %s still held after %d s, routing again', p_State.Team, p_State.Squad,
			tostring(s_Want), math.floor(NARROW_WAIT)))
		p_Ride.Held, p_Ride.YieldSince = nil, nil
		p_Ride.Stage = 'reroute'
	end
	return true
end

function SquadLeaderAI:_ReleaseRide(p_State)
	local s_Ride = p_State.Ride
	if s_Ride == nil then return end
	for l_Id, l_Command in pairs(s_Ride.Commands) do
		local s_Bot = m_BotManager:GetBotById(l_Id)
		if s_Bot ~= nil and s_Bot._RemoteWalk == l_Command then
			s_Bot._RemoteWalk = nil
			s_Bot._FollowWayPoints = {}
			s_Bot._TargetPoint, s_Bot._NextTargetPoint = nil, nil
		end
	end
	_ReleaseVehicle(s_Ride.Entity)
	p_State.Ride = nil
end

---Runs the vehicle phases. true = the squad is mounting, riding or dismounting this tick.
function SquadLeaderAI:_Vehicle(p_State, p_Leader, p_Alive, p_Target, p_Now)
	local s_Ride = p_State.Ride
	if s_Ride == nil and p_State.Armour ~= nil and p_Leader ~= nil then
		-- an armour crew: the key first, then the Crewman kits, then its vehicle (anywhere on the level)
		local s_Armour = p_State.Armour
		if p_Now < (p_State.RideBlockedUntil or 0) then return false end
		if not s_Armour.Claimed then
			if p_Now - s_Armour.ClaimedAt >= ARMOUR_CLAIM_RETRY then
				s_Armour.ClaimedAt = p_Now
				Events:Dispatch('RMCommander:ClaimVehicle', p_Leader.m_Player.id, s_Armour.Name)
			end
			return false
		end
		local s_Kits = g_CommanderAI ~= nil and g_CommanderAI:Kits() or {}
		for _, l_Bot in ipairs(p_Alive) do
			local s_Id = l_Bot.m_Player.id
			if s_Kits[s_Id] ~= nil and s_Kits[s_Id] ~= ARMOUR_KIT and p_Now - (s_Armour.KitAt[s_Id] or -1000.0) >= ARMOUR_KIT_RETRY then
				s_Armour.KitAt[s_Id] = p_Now
				Events:Dispatch('RMCommander:ChangeKit', s_Id, ARMOUR_KIT)
			end
		end
		if p_Now - (p_State.RideChecked or 0) < 5.0 then return true end
		p_State.RideChecked = p_Now
		local s_LeaderPos = _Pos(p_Leader)
		local s_Entity = _ArmourNear(p_State.Team, s_LeaderPos, p_State.Team .. ':' .. p_State.Squad, p_Now, s_Armour.Name)
		if s_Entity == nil then
			-- no vehicle (destroyed, not respawned): hold here, report every 30 s
			for _, l_Bot in ipairs(p_Alive) do _Unfollow(p_State, l_Bot); _Hold(l_Bot, 'hold') end
			if p_Now - (s_Armour.WaitedAt or 0) > 30.0 then
				s_Armour.WaitedAt = p_Now
				-- what is there instead: every multi-seat vehicle within 400 m, by RM name and fun-bots name
				local s_Seen = {}
				local s_It = EntityManager:GetIterator('ServerVehicleEntity')
				local s_E = s_It:Next()
				while s_E ~= nil and #s_Seen < 12 do
					pcall(function()
						local s_C = ControllableEntity(s_E)
						if s_C.entryCount >= 2 and s_C.transform.trans:Distance(s_LeaderPos) < 400.0 then
							s_Seen[#s_Seen + 1] = string.format('%s/%s %dm seat0 %s claim %s', tostring(_RmName(s_C)), tostring(m_Vehicles:GetVehicleNameOfEntity(s_C)),
								math.floor(s_C.transform.trans:Distance(s_LeaderPos)), tostring(s_C:GetPlayerInEntry(0) ~= nil),
								tostring(m_VehicleClaims[s_C.instanceId] and m_VehicleClaims[s_C.instanceId].Key))
						end
					end)
					s_E = s_It:Next()
				end
				m_Logger:Write(string.format('squad %d/%d: armour crew waiting for a %s; near: %s', p_State.Team, p_State.Squad, s_Armour.Name, table.concat(s_Seen, '; ')))
				Events:Dispatch('RMCommander:SquadReport', p_State.Team, p_State.Squad, 'wait', 'waiting for ' .. s_Armour.Name, s_LeaderPos.x, s_LeaderPos.y, s_LeaderPos.z)
			end
			return true
		end
		p_State.Care = nil
		p_State.Ride = { Entity = s_Entity, DriverId = p_Leader.m_Player.id, Commands = {},
			Since = p_Now, Stage = 'mount', Seated = {}, Walked = {}, Armour = true }
		m_Logger:Write(string.format('squad %d/%d: crew mounting its %s %d m away, objective %d m', p_State.Team, p_State.Squad, s_Armour.Name,
			math.floor(s_Entity.transform.trans:Distance(s_LeaderPos)), math.floor(_Flat(s_LeaderPos, p_Target))))
		Events:Dispatch('RMCommander:SquadReport', p_State.Team, p_State.Squad, 'mount', 'crew mounting ' .. s_Armour.Name, s_LeaderPos.x, s_LeaderPos.y, s_LeaderPos.z)
		return true
	end
	if s_Ride == nil then
		-- worth it? a long way, a transport near, not just given one up, and nobody in contact
		if (p_State.Phase ~= 'gather' and p_State.Phase ~= 'move') or p_State.Contact ~= nil then return false end
		if p_Now < (p_State.RideBlockedUntil or 0) or p_Now - (p_State.RideChecked or 0) < 10.0 then return false end
		p_State.RideChecked = p_Now
		local s_LeaderPos = _Pos(p_Leader)
		if _Flat(s_LeaderPos, p_Target) < RIDE_MIN_DISTANCE or #p_Alive < 2 then return false end
		local s_Entity = _TransportNear(p_State.Team, s_LeaderPos, p_State.Team .. ':' .. p_State.Squad, p_Now)
		if s_Entity == nil then return false end
		p_State.Care = nil
		p_State.Ride = { Entity = s_Entity, DriverId = p_Leader.m_Player.id, Commands = {},
			Since = p_Now, Stage = 'mount', Seated = {}, Walked = {} }
		m_Logger:Write(string.format('squad %d/%d: mounting a vehicle %d m away for the %d m to the objective', p_State.Team, p_State.Squad,
			math.floor(s_Entity.transform.trans:Distance(s_LeaderPos)), math.floor(_Flat(s_LeaderPos, p_Target))))
		Events:Dispatch('RMCommander:SquadReport', p_State.Team, p_State.Squad, 'mount', 'mounting up', s_LeaderPos.x, s_LeaderPos.y, s_LeaderPos.z)
		return true
	end

	local s_Entity = s_Ride.Entity
	-- the driver died or the squad has a new leader: get everybody out (only while mounting or riding; the
	-- dismount drill itself must run to its end or the halt/exit stages restart every tick)
	if (s_Ride.Stage == 'mount' or s_Ride.Stage == 'ride') and (p_Leader == nil or p_Leader.m_Player.id ~= s_Ride.DriverId) then
		s_Ride.Stage = 'dismount'
	end
	p_Leader = m_BotManager:GetBotById(s_Ride.DriverId)
	local s_Ok, s_VehiclePos = pcall(function() return s_Entity.transform.trans:Clone() end)
	if not s_Ok or s_VehiclePos == nil then
		self:_ReleaseRide(p_State)
		p_State.RideBlockedUntil = p_Now + RIDE_RETRY
		return false
	end

	if s_Ride.Stage == 'mount' then
		local s_Aboard = 0
		for _, l_Bot in ipairs(p_Alive) do
			local s_Id = l_Bot.m_Player.id
			if _InVehicle(l_Bot, s_Entity) then
				s_Aboard = s_Aboard + 1
				s_Ride.Seated[s_Id] = true
			elseif not _InVehicle(l_Bot) and _Flat(_Pos(l_Bot), s_VehiclePos) < 6.0 and (l_Bot == p_Leader or _Driver(p_Leader, s_Entity)) then
				_Unfollow(p_State, l_Bot)
				-- the driver flag for everybody: without it fun-bots wants one of its own vehicle paths nearby
				local s_Code = l_Bot:_EnterVehicleEntity(s_Entity, true)
				if l_Bot == p_Leader and (s_Code ~= 0 or not _Driver(p_Leader, s_Entity)) then
					-- taken or unusable: forget it and look for another one soon
					m_Logger:Write(string.format('squad %d/%d: the leader cannot drive it (%d), looking for another', p_State.Team, p_State.Squad, s_Code))
					pcall(function() m_VehicleAvoid[s_Entity.instanceId] = p_Now + VEHICLE_AVOID end)
					s_Ride.Stage = 'dismount'
					return true
				end
			elseif not _InVehicle(l_Bot) and p_Now - (s_Ride.Walked[s_Id] or 0) > 8.0 then
				s_Ride.Walked[s_Id] = p_Now
				_Unfollow(p_State, l_Bot)
				if _Walk(l_Bot, 'mount', s_VehiclePos) then s_Ride.Commands[s_Id] = l_Bot._RemoteWalk end
			end
		end
		if p_Now - (s_Ride.MountReportedAt or 0) > 10.0 then
			s_Ride.MountReportedAt = p_Now
			local s_StateName = 'other'
			if g_BotStates ~= nil and p_Leader ~= nil then
				for l_Name, l_State in pairs(g_BotStates.States) do if l_State == p_Leader.m_ActiveState then s_StateName = l_Name end end
			end
			m_Logger:Write(string.format('squad %d/%d mount: %d/%d aboard, leader %s %d m from the vehicle, state %s, %d way-points, remote %s',
				p_State.Team, p_State.Squad, s_Aboard, #p_Alive, p_Leader and p_Leader.m_Player.name or '?',
				p_Leader and math.floor(_Flat(_Pos(p_Leader), s_VehiclePos)) or -1, s_StateName,
				p_Leader and #(p_Leader._FollowWayPoints or {}) or 0, tostring(p_Leader and p_Leader._RemoteWalk and p_Leader._RemoteWalk.CommandId)))
		end
		local s_LeaderAboard = _Driver(p_Leader, s_Entity)
		if s_LeaderAboard and (s_Aboard >= #p_Alive or (s_Ride.LeaderSince ~= nil and p_Now - s_Ride.LeaderSince > 15.0)) then
			local s_Points, s_Reach, s_Note = g_CommanderExecutor:RouteVehicle(p_Leader, p_Target)
			if s_Points == nil and s_Ride.Armour then
				-- no route from here: overwatch where it stands rather than abandon the vehicle
				m_Logger:Write(string.format('squad %d/%d: no vehicle route (%s), overwatching here', p_State.Team, p_State.Squad, tostring(s_Note or s_Reach)))
				s_Ride.Stage = 'overwatch'
				s_Ride.OverwatchSince = p_Now
				return true
			end
			if s_Points == nil then
				m_Logger:Write(string.format('squad %d/%d: no vehicle route (%s), getting out', p_State.Team, p_State.Squad, tostring(s_Note or s_Reach)))
				s_Ride.Stage = 'dismount'
				return true
			end
			if s_Ride.Armour then s_Points, s_Reach = _Standoff(s_Points, p_Target) end
			s_Ride.Reach = s_Reach
			_RideCommand(s_Ride, p_Leader, 'ride', s_Points)
			-- fun-bots' driver waits up to 25 s for passengers of its own accord: the squad already waited
			p_Leader._VehicleWaitTimer = 0.0
			p_Leader._VehicleWaited = 0.0
			s_Ride.Stage = 'ride'
			s_Ride.Anchor, s_Ride.AnchorAt = s_VehiclePos:Clone(), p_Now
			s_Ride.Left, s_Ride.BestToNext = nil, nil
			s_Ride.RideSince = p_Now
			s_Ride.Start = s_VehiclePos:Clone()
			m_Logger:Write(string.format('squad %d/%d: rolling with %d aboard, %d way-points', p_State.Team, p_State.Squad, s_Aboard, #s_Points))
			-- whoever is not aboard walks
			for _, l_Bot in ipairs(p_Alive) do
				if not _InVehicle(l_Bot) then _Walk(l_Bot, 'move', p_Target) end -- not aboard anything: walk
			end
		elseif s_LeaderAboard then
			s_Ride.LeaderSince = s_Ride.LeaderSince or p_Now
			_RideCommand(s_Ride, p_Leader, 'wait', {}) -- the driver waits: no leftover walking points
		elseif p_Now - s_Ride.Since > (s_Ride.Armour and MOUNT_TIMEOUT * 5 or MOUNT_TIMEOUT) then
			m_Logger:Write(string.format('squad %d/%d: mounting took too long, walking', p_State.Team, p_State.Squad))
			if not s_Ride.Armour then pcall(function() m_VehicleAvoid[s_Entity.instanceId] = p_Now + VEHICLE_AVOID end) end
			s_Ride.Stage = 'dismount'
		end
		return true
	end
	-- a mounted crew with a new target, or stuck: route again from where the vehicle stands
	if s_Ride.Stage == 'reroute' then
		if not _Driver(p_Leader, s_Entity) then
			s_Ride.Stage = 'dismount'
			return true
		end
		local s_Points, s_Reach, s_Note = g_CommanderExecutor:RouteVehicle(p_Leader, p_Target)
		if s_Points == nil and not s_Ride.Armour then
			m_Logger:Write(string.format('squad %d/%d: no vehicle route from here (%s), getting out', p_State.Team, p_State.Squad, tostring(s_Note or s_Reach)))
			s_Ride.Stage = 'dismount'
			return true
		end
		if s_Points == nil then
			m_Logger:Write(string.format('squad %d/%d: no vehicle route (%s), overwatching here', p_State.Team, p_State.Squad, tostring(s_Note or s_Reach)))
			s_Ride.Stage = 'overwatch'
			s_Ride.OverwatchSince = p_Now
			return true
		end
		if s_Ride.Armour then s_Points, s_Reach = _Standoff(s_Points, p_Target) end
		s_Ride.Reach = s_Reach
		_RideCommand(s_Ride, p_Leader, 'ride', s_Points)
		p_Leader._VehicleWaitTimer = 0.0
		p_Leader._VehicleWaited = 0.0
		s_Ride.Stage = 'ride'
		s_Ride.Anchor, s_Ride.AnchorAt = s_VehiclePos:Clone(), p_Now
		s_Ride.Left, s_Ride.BestToNext = nil, nil
		s_Ride.RideSince = p_Now
		s_Ride.Start = s_VehiclePos:Clone()
		s_Ride.Moved = false
		m_Logger:Write(string.format('squad %d/%d: %s rolling again, %d way-points', p_State.Team, p_State.Squad, s_Ride.Armour and 'armour' or 'transport', #s_Points))
		return true
	end
	-- overwatch: the vehicle stands at its stand-off and the crew fights from the seats (fun-bots' per-seat
	-- vehicle attacking). It leaves only for a new target (SetObjective -> reroute) or when it lost its driver.
	if s_Ride.Stage == 'overwatch' then
		if not _Driver(p_Leader, s_Entity) then
			s_Ride.Stage = 'dismount'
			return true
		end
		if p_Leader._RemoteWalk ~= s_Ride.Commands[s_Ride.DriverId] then
			_RideCommand(s_Ride, p_Leader, 'wait', {})
		end
		if p_Now - (s_Ride.ReportedAt or 0) > 30.0 then
			s_Ride.ReportedAt = p_Now
			local s_Aboard = 0
			for _, l_Bot in ipairs(p_Alive) do if _InVehicle(l_Bot, s_Entity) then s_Aboard = s_Aboard + 1 end end
			m_Logger:Write(string.format('squad %d/%d: armour overwatch %d m from the objective, %d/%d aboard', p_State.Team, p_State.Squad,
				math.floor(_Flat(s_VehiclePos, p_Target)), s_Aboard, #p_Alive))
			Events:Dispatch('RMCommander:SquadReport', p_State.Team, p_State.Squad, 'overwatch',
				string.format('armour overwatch, %d/%d aboard', s_Aboard, #p_Alive), s_VehiclePos.x, s_VehiclePos.y, s_VehiclePos.z)
		end
		-- stragglers (respawned crew) walk to the vehicle and get in
		for _, l_Bot in ipairs(p_Alive) do
			if not _InVehicle(l_Bot) then
				if _Flat(_Pos(l_Bot), s_VehiclePos) < 6.0 then
					_Unfollow(p_State, l_Bot)
					l_Bot:_EnterVehicleEntity(s_Entity, true)
				elseif p_Now - (s_Ride.Walked[l_Bot.m_Player.id] or 0) > 8.0 then
					s_Ride.Walked[l_Bot.m_Player.id] = p_Now
					_Unfollow(p_State, l_Bot)
					_Walk(l_Bot, 'mount', s_VehiclePos)
				end
			end
		end
		return true
	end

	if s_Ride.Stage == 'ride' then
		if p_Leader ~= nil and p_Leader._RemoteWalk ~= s_Ride.Commands[s_Ride.DriverId] then
			-- a newer command owns the driver (a human order, a contact): let go without halting or ejecting anyone
			self:_ReleaseRide(p_State)
			p_State.RideBlockedUntil = p_Now + RIDE_RETRY
			return true
		end
		if not _Driver(p_Leader, s_Entity) then
			s_Ride.Stage = 'dismount'
			return true
		end
		-- progress = along the route: a way-point passed, or 3 m closer to the next one than ever before. Not mere
		-- displacement: a stalled vehicle backing up and trying again moves 3-5 m to and fro and reset the anchor
		-- for minutes (attempt 56: a transport held 11 m before its next point at (22,314) for over 3 minutes)
		local s_Left = #(p_Leader._FollowWayPoints or {})
		local s_NextPoint = p_Leader._TargetPoint and p_Leader._TargetPoint.Position or nil
		local s_ToNext = s_NextPoint and _Flat(s_VehiclePos, s_NextPoint) or 0.0
		if s_Ride.Left == nil or s_Left < s_Ride.Left then
			s_Ride.Left, s_Ride.BestToNext, s_Ride.AnchorAt = s_Left, s_ToNext, p_Now
		elseif s_ToNext < (s_Ride.BestToNext or math.huge) - 3.0 then
			s_Ride.BestToNext, s_Ride.AnchorAt = s_ToNext, p_Now
		elseif s_Left > s_Ride.Left then
			s_Ride.Left, s_Ride.BestToNext = s_Left, s_ToNext -- a new route: progress is measured on it from here
		end
		if not s_Ride.Moved and s_VehiclePos:Distance(s_Ride.Start) >= 5.0 then s_Ride.Moved = true end
		-- what the driver is doing (while the ride is new in this code): every 10 s
		if p_Now - (s_Ride.ReportedAt or 0) > 10.0 then
			s_Ride.ReportedAt = p_Now
			local s_Ok, s_Line = pcall(function()
				local s_State = 'other'
				if g_BotStates ~= nil then
					for l_Name, l_State in pairs(g_BotStates.States) do if l_State == p_Leader.m_ActiveState then s_State = l_Name end end
				end
				local s_Velocity = PhysicsEntity(s_Entity).velocity
				-- where it stands, where it wants to go, and whether that point is ahead of the nose (dot) or
				-- blocked (a physics raycast from the vehicle towards the point hits something before it)
				local s_Next = p_Leader._TargetPoint and p_Leader._TargetPoint.Position or nil
				local s_Geometry = ''
				if s_Next ~= nil then
					local s_Forward = s_Entity.transform.forward
					local s_Dx, s_Dz = s_Next.x - s_VehiclePos.x, s_Next.z - s_VehiclePos.z
					local s_Len = math.max(0.01, math.sqrt(s_Dx * s_Dx + s_Dz * s_Dz))
					local s_Dot = (s_Dx * s_Forward.x + s_Dz * s_Forward.z) / s_Len
					local s_Hit = 'no hit'
					-- from 4 m ahead of the origin (a ray from the origin hits the vehicle's own hull 1 m out)
					local s_From = Vec3(s_VehiclePos.x + s_Forward.x * 4.0, s_VehiclePos.y + 0.5, s_VehiclePos.z + s_Forward.z * 4.0)
					local s_To = Vec3(s_Next.x, s_Next.y + 0.5, s_Next.z)
					local s_Rays = RaycastManager:CollisionRaycast(s_From, s_To, 1, 0,
						RayCastFlags.DontCheckWater | RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll | RayCastFlags.CheckDetailMesh)
					if s_Rays ~= nil and #s_Rays > 0 and s_Rays[1].position ~= nil then
						local s_KindOk, s_Kind = pcall(function() return s_Rays[1].rigidBody and s_Rays[1].rigidBody.typeInfo.name or 'terrain' end)
						local s_NormalY = s_Rays[1].normal and s_Rays[1].normal.y or 0
						s_Hit = string.format('hit %.0f m out at (%.0f,%.0f,%.0f) %s ny %.2f', s_Rays[1].position:Distance(s_From), s_Rays[1].position.x, s_Rays[1].position.y, s_Rays[1].position.z,
							s_KindOk and tostring(s_Kind) or '?', s_NormalY)
					end
					-- the inputs the driver actually applies this tick (nil levels = the input is disabled on the player)
					local s_Input = p_Leader.m_Player.input
					local s_Throttle = s_Input and s_Input:GetLevel(EntryInputActionEnum.EIAThrottle) or nil
					local s_Brake = s_Input and s_Input:GetLevel(EntryInputActionEnum.EIABrake) or nil
					local s_Yaw = s_Input and s_Input:GetLevel(EntryInputActionEnum.EIAYaw) or nil
					s_Geometry = string.format(' at (%.0f,%.0f,%.0f) next (%.0f,%.0f,%.0f) %.0f m dot %.2f %s; inputs throttle %s brake %s yaw %s move-mode %s driver %s',
						s_VehiclePos.x, s_VehiclePos.y, s_VehiclePos.z, s_Next.x, s_Next.y, s_Next.z, s_Len, s_Dot, s_Hit,
						tostring(s_Throttle), tostring(s_Brake), tostring(s_Yaw), tostring(p_Leader.m_ActiveMoveMode),
						tostring(s_Entity:GetPlayerInEntry(0) == p_Leader.m_Player))
				end
				return string.format('state %s remote %s points %d target %s speed-mode %s seat %s vehicle speed %.1f wait %.1f moved %s%s',
					s_State, tostring(p_Leader._RemoteWalk and p_Leader._RemoteWalk.CommandId), #(p_Leader._FollowWayPoints or {}),
					tostring(p_Leader._TargetPoint ~= nil), tostring(p_Leader.m_ActiveSpeedValue), tostring(p_Leader.m_Player.controlledEntryId),
					math.sqrt(s_Velocity.x ^ 2 + s_Velocity.z ^ 2), tonumber(p_Leader._VehicleWaitTimer) or -1, tostring(s_Ride.Moved), s_Geometry)
			end)
			m_Logger:Write(string.format('squad %d/%d ride: %s', p_State.Team, p_State.Squad, s_Ok and s_Line or ('error ' .. tostring(s_Line))))
		end
		-- narrow passages ahead: claim, or yield to the vehicle that holds the claim
		local s_Yield = self:_NarrowPassage(p_State, s_Ride, p_Leader, s_Entity, s_VehiclePos, p_Now)
		if s_Yield then return true end
		-- stuck: no progress for RIDE_STUCK once it rolled, or never rolling at all within 40 s
		local s_Stuck = (s_Ride.Moved and p_Now - s_Ride.AnchorAt > RIDE_STUCK) or (not s_Ride.Moved and p_Now - s_Ride.RideSince > 60.0)
		local s_Arrived = _Flat(s_VehiclePos, s_Ride.Reach) <= 8.0 or #(p_Leader._FollowWayPoints or {}) == 0
		if s_Ride.Armour and (s_Stuck or s_Arrived) then
			local s_Armour = p_State.Armour or { Reroutes = 0 }
			if s_Stuck and s_Armour.Reroutes < ARMOUR_REROUTES and _Flat(s_VehiclePos, p_Target) > ARMOUR_STANDOFF * 1.5 then
				s_Armour.Reroutes = s_Armour.Reroutes + 1
				m_Logger:Write(string.format('squad %d/%d: armour stuck %d m from the objective, re-routing (%d)', p_State.Team, p_State.Squad,
					math.floor(_Flat(s_VehiclePos, p_Target)), s_Armour.Reroutes))
				s_Ride.Stage = 'reroute'
			else
				m_Logger:Write(string.format('squad %d/%d: armour %s, overwatching %d m from the objective', p_State.Team, p_State.Squad,
					s_Stuck and 'stuck' or 'at its stand-off', math.floor(_Flat(s_VehiclePos, p_Target))))
				s_Ride.Stage = 'overwatch'
				s_Ride.OverwatchSince = p_Now
				_RideCommand(s_Ride, p_Leader, 'wait', {})
			end
			return true
		end
		-- a transport stuck far from the objective first routes again from where it stands (off its route after
		-- backing up, attempt 62: the next point 30 m away behind a wall), at most TRANSPORT_REROUTES times
		if s_Stuck and not s_Arrived and (s_Ride.Reroutes or 0) < TRANSPORT_REROUTES and _Driver(p_Leader, s_Entity) then
			s_Ride.Reroutes = (s_Ride.Reroutes or 0) + 1
			m_Logger:Write(string.format('squad %d/%d: transport stuck %d m from the objective at (%.0f,%.0f,%.0f), re-routing (%d)', p_State.Team, p_State.Squad,
				math.floor(_Flat(s_VehiclePos, p_Target)), s_VehiclePos.x, s_VehiclePos.y, s_VehiclePos.z, s_Ride.Reroutes))
			s_Ride.Stage = 'reroute'
			return true
		end
		if s_Stuck or s_Arrived then
			m_Logger:Write(string.format('squad %d/%d: %s, dismounting %d m from the objective at (%.0f,%.0f,%.0f)', p_State.Team, p_State.Squad,
				s_Stuck and 'vehicle stuck' or 'arrived', math.floor(_Flat(s_VehiclePos, p_Target)), s_VehiclePos.x, s_VehiclePos.y, s_VehiclePos.z))
			if s_Stuck then
				pcall(function() m_Wrecks[s_Entity.instanceId] = { Pos = s_VehiclePos:Clone(), Entity = s_Entity } end)
			end
			s_Ride.Stage = 'dismount'
		end
		return true
	end

	-- dismount drill: the vehicle halts, the passengers get out one per tick, the driver last; then the squad
	-- forms up and walks on. (All seats emptied in one tick on a rolling vehicle crashed VeniceEXT once.)
	if s_Ride.Stage == 'dismount' then
		s_Ride.Stage = 'halt'
		s_Ride.HaltSince = p_Now
		if p_Leader ~= nil and p_Leader._RemoteWalk == s_Ride.Commands[s_Ride.DriverId] then
			_RideCommand(s_Ride, p_Leader, 'halt', {})
		end
	end
	if s_Ride.Stage == 'halt' then
		local s_Ok2, s_Speed = pcall(function()
			local s_V = PhysicsEntity(s_Entity).velocity
			return math.sqrt(s_V.x * s_V.x + s_V.z * s_V.z)
		end)
		if (s_Ok2 and s_Speed < 1.0) or p_Now - s_Ride.HaltSince > 6.0 or not _Driver(p_Leader, s_Entity) then
			s_Ride.Stage = 'exit'
		end
		return true
	end
	if s_Ride.Stage == 'exit' then
		-- one passenger per tick, then the driver
		for _, l_Bot in ipairs(p_Alive) do
			if l_Bot ~= p_Leader and _InVehicle(l_Bot, s_Entity) then
				pcall(function() l_Bot:ExitVehicle() end)
				return true
			end
		end
		if _InVehicle(p_Leader, s_Entity) then
			pcall(function() p_Leader:ExitVehicle() end)
			return true
		end
		-- everybody out
		Events:Dispatch('RMCommander:SquadReport', p_State.Team, p_State.Squad, 'dismount', 'dismounted', s_VehiclePos.x, s_VehiclePos.y, s_VehiclePos.z)
		local s_WasArmour = s_Ride.Armour
		self:_ReleaseRide(p_State)
		p_State.RideBlockedUntil = p_Now + (s_WasArmour and ARMOUR_RETRY or RIDE_RETRY)
		p_State.Phase = p_State.Objective == nil and 'idle' or (p_State.Objective.kind == 'hold' and 'hold' or 'gather')
		p_State.GatherSince = p_Now
		p_State.MovedAt = nil
		return false
	end
	return false
end

-- ─── the squad leader's update ──────────────────────────────────────────────

function SquadLeaderAI:_Leader(p_State, p_Alive)
	-- the engine's squad leader if alive, else the lowest id, and ask the engine to make it the leader
	local s_Leader = nil
	for _, l_Bot in ipairs(p_Alive) do
		if l_Bot.m_Player.isSquadLeader then s_Leader = l_Bot break end
	end
	if s_Leader == nil and #p_Alive > 0 and _HumanLeader(p_State.Team, p_State.Squad) == nil then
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

---A bot that holds a route and does not move: a member stood at one spot through gather, mount and move for ten
---minutes (XP1_001, attempt 16: alive, state Moving, way-points re-issued every 8 s, never a metre), took the lead
---when the leader died and held the squad there. The stuck detector only watches the leader's progress to its next
---point; this watches every member. No metre and a half in FROZEN_SECONDS with a point pending: a follower is routed
---to its leader over the mesh (following has no route of its own); anything else is REPORTED with its spot and command,
---never respawned: killing it hid mesh defects (the walk mesh over the highway embankment) at a ticket each.
function SquadLeaderAI:_Frozen(p_State, p_Alive, p_Now, p_Leader)
	for _, l_Bot in ipairs(p_Alive) do
		local s_Next = l_Bot._FollowWayPoints and l_Bot._FollowWayPoints[1]
		local s_Pos = _Pos(l_Bot)
		-- a bot in a firefight stands and shoots on purpose (the first respawn hit a leader with 3 targets)
		local s_Fighting = l_Bot._ShootPlayer ~= nil or (g_BotStates ~= nil and l_Bot.m_ActiveState == g_BotStates.States.Attacking)
		local s_Pending = s_Next ~= nil and s_Next.Position ~= nil and not _InVehicle(l_Bot) and not s_Fighting and _Flat(s_Pos, s_Next.Position) > 3.0
		local s_Anchor = l_Bot._FrozenAnchor
		if not s_Pending then
			l_Bot._FrozenAnchor = nil
		elseif s_Anchor == nil or _Flat(s_Anchor.Pos, s_Pos) > FROZEN_MOVE then
			l_Bot._FrozenAnchor = { Pos = Vec3(s_Pos.x, s_Pos.y, s_Pos.z), At = p_Now }
		elseif p_Now - s_Anchor.At > FROZEN_SECONDS and l_Bot._FollowTargetPlayer ~= nil and not s_Anchor.Nudged and p_Leader ~= nil and l_Bot ~= p_Leader then
			-- a follower standing still (8 of 10 frozen bots of attempt 18, the leader 9-237 m away): the follow
			-- mode has no route of its own, so give it one over the mesh first; a second 45 s is reported
			s_Anchor.Nudged = true
			s_Anchor.At = p_Now
			_Unfollow(p_State, l_Bot)
			local s_LeaderPos = _Pos(p_Leader)
			local s_Routed = _Walk(l_Bot, 'catchup', s_LeaderPos)
			m_Logger:Write(string.format('squad %d/%d: %s frozen following at (%.0f,%.0f,%.0f), the leader %.0f m away: %s', p_State.Team, p_State.Squad,
				l_Bot.m_Player.name, s_Pos.x, s_Pos.y, s_Pos.z, _Flat(s_Pos, s_LeaderPos), s_Routed and 'routed to it over the mesh' or 'no route from here'))
		elseif p_Now - s_Anchor.At > FROZEN_SECONDS then
			local s_Text = string.format('%s frozen at (%.0f,%.0f,%.0f) for %.0f s with %d way-points, the next %.0f m away (command %s, following %s)',
				l_Bot.m_Player.name, s_Pos.x, s_Pos.y, s_Pos.z, p_Now - s_Anchor.At, #l_Bot._FollowWayPoints, _Flat(s_Pos, s_Next.Position),
				tostring(l_Bot._RemoteWalk and l_Bot._RemoteWalk.CommandId), tostring(l_Bot._FollowTargetPlayer ~= nil))
			m_Logger:Write(string.format('squad %d/%d: %s', p_State.Team, p_State.Squad, s_Text))
			Events:Dispatch('RMCommander:SquadReport', p_State.Team, p_State.Squad, 'frozen', s_Text, s_Pos.x, s_Pos.y, s_Pos.z)
			-- once per spot: the anchor stays, so the same bot standing on is not reported again until it moves
			s_Anchor.At = math.huge
		end
	end
end

-- ─── anti-tank: a squad's launcher bot goes after enemy armour the team has seen ──────────────────
-- Attempt 38's census: launcher bots and crewed enemy armour were never within launcher range in a whole match
-- (closest 316 m, median 535-571 m): armour holds off at its stand-off and the launcher bot stays with its squad.
-- A team KNOWS an enemy armoured vehicle when one of its bots within AT_SEEN_RANGE has a clear line to it (checked
-- a few rays per refresh); the known position is kept AT_MEMORY s. A squad whose launcher bot is within
-- AT_HUNT_RANGE of known armour sends it to a firing spot on the walk mesh AT_SPOT_MIN..AT_SPOT_MAX from the
-- vehicle with a clear line to it, nearest to the bot; fun-bots' own attack fires the launcher once it sees the
-- vehicle within Config.MaxShootDistanceRocket. The hunter is out of the squad's formation and contact drill.
local AT_SEEN_RANGE = 400.0
local AT_MEMORY = 30.0
local AT_REFRESH = 2.0
local AT_RAYS = 8
local AT_HUNT_RANGE = 450.0
local AT_SPOT_MIN, AT_SPOT_MAX = 70.0, 130.0
local AT_HUNT_TIME = 120.0
local m_KnownArmour = {} -- team -> instanceId -> { Pos, Name, SeenAt, Entity }
local m_ArmourRefreshAt = {}

local function _IsArmour(p_Name)
	local s_Name = string.lower(tostring(p_Name))
	return s_Name:find('t90') or s_Name:find('m1a') or s_Name:find('abrams') or s_Name:find('lav') or s_Name:find('btr')
		or s_Name:find('bmp') or s_Name:find('m1128') or s_Name:find('sprut') or s_Name:find('2s25') or s_Name:find('tunguska') or s_Name:find('linebacker')
end

local function _ClearLine(p_From, p_To, p_ToEntity)
	local s_Ok, s_Hits = pcall(function()
		return RaycastManager:CollisionRaycast(p_From, p_To, 1, 0, RayCastFlags.DontCheckWater | RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll)
	end)
	if not s_Ok or s_Hits == nil or #s_Hits == 0 or s_Hits[1].position == nil then return true end
	-- the vehicle itself answering is a clear line
	return s_Hits[1].position:Distance(p_To) < 4.0
end

---Refreshes what a team knows of enemy armour (budgeted), returns the known list.
local function _KnownArmour(p_Team, p_Now)
	m_KnownArmour[p_Team] = m_KnownArmour[p_Team] or {}
	local s_Known = m_KnownArmour[p_Team]
	if p_Now - (m_ArmourRefreshAt[p_Team] or -100) >= AT_REFRESH then
		m_ArmourRefreshAt[p_Team] = p_Now
		local s_Friends = {}
		for _, l_Bot in ipairs(m_BotManager:GetBots(p_Team)) do
			if l_Bot.m_Player ~= nil and l_Bot.m_Player.soldier ~= nil then s_Friends[#s_Friends + 1] = l_Bot end
		end
		local s_Rays = 0
		local s_Iterator = EntityManager:GetIterator('ServerVehicleEntity')
		local s_Entity = s_Iterator:Next()
		while s_Entity ~= nil and s_Rays < AT_RAYS do
			pcall(function()
				local s_C = ControllableEntity(s_Entity)
				local s_Driver = s_C:GetPlayerInEntry(0)
				local s_Name = m_Vehicles:GetVehicleNameOfEntity(s_C)
				if s_Driver ~= nil and s_Driver.teamId ~= p_Team and _IsArmour(s_Name) then
					local s_Pos = s_C.transform.trans
					local s_Target = Vec3(s_Pos.x, s_Pos.y + 1.5, s_Pos.z)
					-- the nearest friends first, one ray each until one sees it
					table.sort(s_Friends, function(p_A, p_B) return _Pos(p_A):Distance(s_Pos) < _Pos(p_B):Distance(s_Pos) end)
					for _, l_Friend in ipairs(s_Friends) do
						local s_Here = _Pos(l_Friend)
						if s_Here:Distance(s_Pos) > AT_SEEN_RANGE or s_Rays >= AT_RAYS then break end
						s_Rays = s_Rays + 1
						if _ClearLine(Vec3(s_Here.x, s_Here.y + 1.6, s_Here.z), s_Target) then
							s_Known[s_C.instanceId] = { Pos = s_Pos:Clone(), Name = tostring(s_Name), SeenAt = p_Now, Entity = s_C }
							break
						end
					end
				end
			end)
			s_Entity = s_Iterator:Next()
		end
	end
	local s_List = {}
	for l_Id, l_Armour in pairs(s_Known) do
		local s_Alive = pcall(function() return l_Armour.Entity.transform end)
		if p_Now - l_Armour.SeenAt > AT_MEMORY or not s_Alive then s_Known[l_Id] = nil else s_List[#s_List + 1] = l_Armour end
	end
	return s_List
end

---A firing spot on the walk mesh AT_SPOT_MIN..AT_SPOT_MAX from the armour with a clear line to it, nearest to the bot.
local function _FiringSpot(p_Bot, p_Armour)
	local s_NavZones = require('NavZones')
	local s_Mesh = s_NavZones:GetMesh()
	if s_Mesh == nil then return nil end
	local s_Here = _Pos(p_Bot)
	local s_Best, s_BestD = nil, math.huge
	local s_Rays = 0
	local s_Candidates = s_NavZones:PointsAround(s_Mesh, p_Armour.Pos, AT_SPOT_MAX) or {}
	table.sort(s_Candidates, function(p_A, p_B) return s_Mesh.Points[p_A].Position:Distance(s_Here) < s_Mesh.Points[p_B].Position:Distance(s_Here) end)
	for _, l_Index in ipairs(s_Candidates) do
		local s_P = s_Mesh.Points[l_Index].Position
		local s_D = s_P:Distance(p_Armour.Pos)
		if s_D >= AT_SPOT_MIN and s_D <= AT_SPOT_MAX then
			s_Rays = s_Rays + 1
			if _ClearLine(Vec3(s_P.x, s_P.y + 1.6, s_P.z), Vec3(p_Armour.Pos.x, p_Armour.Pos.y + 1.5, p_Armour.Pos.z)) then
				return s_P
			end
			if s_Rays >= 12 then break end
		end
	end
	return nil
end

function SquadLeaderAI:_AntiTank(p_State, p_Leader, p_Alive, p_Now)
	local s_Hunt = p_State.Hunt
	if s_Hunt ~= nil then
		local s_Bot = s_Hunt.Bot
		_KnownArmour(p_State.Team, p_Now) -- refresh and forget what nobody has seen for AT_MEMORY
		local s_Known = m_KnownArmour[p_State.Team] and m_KnownArmour[p_State.Team][s_Hunt.Id]
		local s_Done = nil
		if s_Bot.m_Player == nil or s_Bot.m_Player.soldier == nil then s_Done = 'the hunter died'
		elseif s_Known == nil then s_Done = 'the armour is gone or out of sight'
		elseif p_Now - s_Hunt.Since > AT_HUNT_TIME then s_Done = 'out of time' end
		if s_Done ~= nil then
			m_Logger:Write(string.format('squad %d/%d: AT hunt by %s ends: %s', p_State.Team, p_State.Squad, tostring(s_Bot.m_Player and s_Bot.m_Player.name), s_Done))
			p_State.Hunt = nil
		end
		return
	end
	if p_Now - (p_State.HuntCheckedAt or 0) < 5.0 then return end
	p_State.HuntCheckedAt = p_Now
	local s_Armour = _KnownArmour(p_State.Team, p_Now)
	if #s_Armour == 0 then return end
	for _, l_Bot in ipairs(p_Alive) do
		local s_Gadget = l_Bot.m_PrimaryGadget
		if s_Gadget ~= nil and (s_Gadget.type == WeaponTypes.Rocket or s_Gadget.type == WeaponTypes.MissileLand) and not _InVehicle(l_Bot)
			and not (p_State.Care and p_State.Care.Carer == l_Bot) then
			local s_Here = _Pos(l_Bot)
			local s_Target, s_TargetD = nil, AT_HUNT_RANGE
			for _, l_Armour in ipairs(s_Armour) do
				local s_D = s_Here:Distance(l_Armour.Pos)
				if s_D < s_TargetD then s_Target, s_TargetD = l_Armour, s_D end
			end
			if s_Target ~= nil then
				local s_Spot = s_TargetD <= AT_SPOT_MAX and s_Here or _FiringSpot(l_Bot, s_Target)
				if s_Spot ~= nil then
					_Unfollow(p_State, l_Bot)
					if s_Spot == s_Here or _Walk(l_Bot, 'at-hunt', s_Spot) then
						local s_Id = nil
						for l_Id, l_Known in pairs(m_KnownArmour[p_State.Team]) do if l_Known == s_Target then s_Id = l_Id end end
						p_State.Hunt = { Bot = l_Bot, Id = s_Id, Since = p_Now }
						m_Logger:Write(string.format('squad %d/%d: AT hunt: %s (%s) goes for %s %.0f m away, firing spot %.0f m from it',
							p_State.Team, p_State.Squad, l_Bot.m_Player.name, tostring(s_Gadget.name), s_Target.Name, s_TargetD, s_Spot:Distance(s_Target.Pos)))
						Events:Dispatch('RMCommander:SquadReport', p_State.Team, p_State.Squad, 'at-hunt',
							string.format('%s hunting %s', l_Bot.m_Player.name, s_Target.Name), s_Spot.x, s_Spot.y, s_Spot.z)
						return
					end
				end
			end
		end
	end
end

---A squad led by a human: contact drill, else the human's SL marker, else follow the human.
function SquadLeaderAI:_HumanLed(p_State, p_Human, p_All, p_Alive, p_Now)
	if not p_State.HumanLed then
		p_State.HumanLed = true
		self:_ReleaseRide(p_State)
		p_State.Objective = nil
		p_State.Phase = 'human'
		p_State.Placed = {}
		p_State.SLIssued = {}
		m_Logger:Write(string.format('squad %d/%d: led by %s (human), its bots take the SL markers', p_State.Team, p_State.Squad, p_Human.name))
	end
	local s_HumanPos = p_Human.soldier and p_Human.soldier.worldTransform.trans or nil
	-- the bot nearest the human leads the base of fire in a contact
	local s_BotLead, s_Best = nil, math.huge
	for _, l_Bot in ipairs(p_Alive) do
		local s_D = s_HumanPos and _Flat(_Pos(l_Bot), s_HumanPos) or 0
		if s_D < s_Best then s_BotLead, s_Best = l_Bot, s_D end
	end
	if s_BotLead == nil then return end
	self:_Frozen(p_State, p_Alive, p_Now, s_BotLead)
	if self:_Contact(p_State, s_BotLead, p_Alive, p_Now) then
		p_State.SLIssued = {} -- after the contact every bot gets its order again
		return
	end
	local s_Order = p_State.SLOrder
	p_State.SLIssued = p_State.SLIssued or {}
	if s_Order == nil then
		-- no marker: on the squad leader
		for _, l_Bot in ipairs(p_Alive) do
			if p_Human.soldier ~= nil then
				_Follow(self, p_State, l_Bot, { m_Player = p_Human })
			elseif p_State.SLIssued[l_Bot.m_Player.id] ~= 'wait' then
				-- the squad leader is down: hold where they are until they are back
				_Unfollow(p_State, l_Bot)
				_Hold(l_Bot, 'sl-wait')
				p_State.SLIssued[l_Bot.m_Player.id] = 'wait'
			end
		end
		return
	end
	local s_Tag = s_Order.Kind == 'attack' and 'assault' or 'moveup'
	local s_N = #p_Alive
	for l_Index, l_Bot in ipairs(p_Alive) do
		local s_Id = l_Bot.m_Player.id
		-- a spot on a ring around the marker, so the squad spreads out instead of stacking on one point
		local s_Angle = (l_Index - 1) / math.max(1, s_N) * 2.0 * math.pi
		local s_Radius = s_N > 1 and SL_SPREAD or 0.0
		local s_Spot = Vec3(s_Order.Pos.x + math.cos(s_Angle) * s_Radius, s_Order.Pos.y, s_Order.Pos.z + math.sin(s_Angle) * s_Radius)
		local s_Mark = p_State.SLIssued[s_Id]
		if type(s_Mark) ~= 'table' or s_Mark.Seq ~= s_Order.Seq then s_Mark = nil end
		if _Flat(_Pos(l_Bot), s_Spot) <= SL_ARRIVE then
			if s_Mark == nil or not s_Mark.Held then
				_Unfollow(p_State, l_Bot)
				_Hold(l_Bot, 'sl-' .. s_Order.Kind)
				p_State.SLIssued[s_Id] = { Seq = s_Order.Seq, Held = true, At = p_Now }
			end
		elseif s_Mark == nil or s_Mark.Held or (p_Now - s_Mark.At > SL_REISSUE and #(l_Bot._FollowWayPoints or {}) == 0) then
			_Unfollow(p_State, l_Bot)
			-- a spot off the mesh: the marker itself
			if _Walk(l_Bot, s_Tag, s_Spot) or _Walk(l_Bot, s_Tag, s_Order.Pos) then
				p_State.SLIssued[s_Id] = { Seq = s_Order.Seq, At = p_Now }
			end
		end
	end
end

function SquadLeaderAI:_Update(p_State, p_Now)
	local s_Objective = p_State.Objective
	local s_All, s_Alive = _Members(p_State.Team, p_State.Squad)
	local s_Human = _HumanLeader(p_State.Team, p_State.Squad)
	if s_Human ~= nil then
		if #s_Alive > 0 then self:_HumanLed(p_State, s_Human, s_All, s_Alive, p_Now) end
		return
	elseif p_State.HumanLed then
		-- the human left the squad or gave up the lead: the bots wait for the commander AI's next objective
		p_State.HumanLed = nil
		p_State.SLOrder = nil
		p_State.Phase = 'idle'
		for _, l_Bot in ipairs(s_Alive) do _Unfollow(p_State, l_Bot) end
		m_Logger:Write(string.format('squad %d/%d: no human squad leader any more', p_State.Team, p_State.Squad))
	end
	if #s_Alive == 0 then
		if p_State.Contact ~= nil then
			self:_ContactReport(p_State, p_State.Contact, 0, p_Now, 'wiped')
			p_State.Contact = nil
		end
		self:_ReleaseRide(p_State)
		if s_Objective ~= nil and #s_All > 0 and not p_State.Done then _Report(p_State, 'failed', 'squad wiped out') end
		p_State.Phase = s_Objective and 'gather' or 'idle'
		p_State.Placed = {}
		return
	end
	local s_Leader = self:_Leader(p_State, s_Alive)
	if p_State.Ride ~= nil then
		local s_Target = s_Objective and Vec3(s_Objective.x, s_Objective.y, s_Objective.z) or p_State.Ride.Entity.transform.trans
		if self:_Vehicle(p_State, s_Leader, s_Alive, s_Target, p_Now) then return end
	end
	if s_Leader == nil or s_Objective == nil then return end
	local s_LeaderPos = _Pos(s_Leader)
	local s_Target = Vec3(s_Objective.x, s_Objective.y, s_Objective.z)
	local s_Care = p_State.Care

	-- the leader never does care tasks itself unless it is the only one; care runs beside the phase
	self:_Care(p_State, s_Leader, s_All, s_Alive, p_Now)
	s_Care = p_State.Care
	self:_Frozen(p_State, s_Alive, p_Now, s_Leader)
	-- the launcher bot hunting enemy armour is out of the formation and the contact drill until the hunt ends
	self:_AntiTank(p_State, s_Leader, s_Alive, p_Now)
	if p_State.Hunt ~= nil and p_State.Hunt.Bot ~= s_Leader then
		local s_Rest = {}
		for _, l_Bot in ipairs(s_Alive) do if l_Bot ~= p_State.Hunt.Bot then s_Rest[#s_Rest + 1] = l_Bot end end
		s_Alive = s_Rest
	end

	-- riding: the vehicle phases own the squad (no contact drill from a seat)
	if p_State.Ride ~= nil or p_State.Phase == 'gather' or p_State.Phase == 'move' or p_State.Armour ~= nil then
		if self:_Vehicle(p_State, s_Leader, s_Alive, s_Target, p_Now) then return end
	end

	-- in contact the drill owns the squad (not while holding in main: RM's PreGame)
	if p_State.Phase ~= 'hold' and self:_Contact(p_State, s_Leader, s_Alive, p_Now) then
		return
	end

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
		-- the members keep a wedge behind the leader (slots re-aimed every FORMATION_EVERY s, straight to them);
		-- one that fell far behind routes to the leader over the mesh instead
		if p_Now - (p_State.FormedAt or 0) >= FORMATION_EVERY then
			p_State.FormedAt = p_Now
			local s_Index = 0
			for _, l_Bot in ipairs(s_Alive) do
				if l_Bot ~= s_Leader and not (s_Care and s_Care.Carer == l_Bot) then
					s_Index = s_Index + 1
					local s_Slot = _Slot(s_Leader, s_Index)
					local s_Here = _Pos(l_Bot)
					if _Flat(s_Here, s_Slot) > FORMATION_LOST or _Flat(s_Here, s_LeaderPos) > REGROUP_SPREAD then
						if p_Now - (l_Bot.m_StragglerAt or 0) > 12.0 then
							l_Bot.m_StragglerAt = p_Now
							_Unfollow(p_State, l_Bot)
							_Walk(l_Bot, 'catchup', s_LeaderPos)
						end
					else
						_Unfollow(p_State, l_Bot)
						g_CommanderExecutor:CommandBot(l_Bot, 'form', { { SpeedMode = BotMoveSpeeds.Sprint, Position = s_Slot } })
					end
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
			-- defending: the threat comes from the enemy's side; posts are cover points on that side of the
			-- flag (raycast-confirmed against a point 60 m out), the ring is the fallback
			local s_Threat = nil
			if s_Objective.kind ~= 'attack' and g_CommanderAI ~= nil and g_CommanderAI.m_State ~= nil then
				local s_Nearest = nil
				for _, l_Flag in ipairs(g_CommanderAI.m_State.flags or {}) do
					local s_Owner = math.tointeger(tonumber(l_Flag.owner) or 0) or 0
					if s_Owner ~= p_State.Team and l_Flag.x ~= nil then
						local s_D = math.sqrt((l_Flag.x - s_Target.x) ^ 2 + (l_Flag.z - s_Target.z) ^ 2)
						if s_D > 20 and (s_Nearest == nil or s_D < s_Nearest) then
							s_Nearest = s_D
							s_Threat = Vec3(s_Target.x + (l_Flag.x - s_Target.x) / s_D * 60.0, s_Target.y, s_Target.z + (l_Flag.z - s_Target.z) / s_D * 60.0)
						end
					end
				end
			end
			local s_Budget = RAYS_PER_TICK
			local s_Index = 0
			for _, l_Bot in ipairs(s_Alive) do
				if l_Bot ~= s_Leader and not (s_Care and s_Care.Carer == l_Bot) then
					s_Index = s_Index + 1
					local s_Spot = _Ring(s_Target, s_Radius, #s_Alive - 1, s_Index)
					if s_Threat ~= nil and p_State.Placed[l_Bot.m_Player.id] == nil then
						-- towards the threat: the ring point biased 10 m that way, then the nearest cover
						local s_Biased = Vec3(s_Spot.x + (s_Threat.x - s_Target.x) / 6.0, s_Spot.y, s_Spot.z + (s_Threat.z - s_Target.z) / 6.0)
						local s_Cover
						s_Cover, s_Budget = _CoverFor({ m_Player = l_Bot.m_Player, _Probe = s_Biased }, s_Threat, s_Budget)
						if s_Cover ~= nil then s_Spot = s_Cover end
					end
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
	for _, l_Player in pairs(PlayerManager:GetPlayers()) do
		if l_Player.isSquadLeader and l_Player.squadId ~= 0 and not m_Utilities:isBot(l_Player) then
			_State(self, l_Player.teamId, l_Player.squadId)
		end
	end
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
				m_Logger:Write(string.format('squad %d/%d %s%s %s -> (%d, %d) %d/%d alive, leader %s at %s, %s way-points%s, targets %d attacking %d noshoot %d',
					l_State.Team, l_State.Squad, tostring(l_State.Phase), l_State.Contact and '+CONTACT' or '', tostring(l_State.Objective.kind),
					math.floor(l_State.Objective.x), math.floor(l_State.Objective.z), #s_Alive, #s_All,
					s_Leader and s_Leader.m_Player.name or '-',
					s_Where and string.format('(%d, %d, %d)', math.floor(s_Where.x), math.floor(s_Where.y), math.floor(s_Where.z)) or '-',
					s_Leader and tostring(#(s_Leader._FollowWayPoints or {})) or '-',
					(s_Leader and s_Leader._RemoteWalk == nil) and ', NOT remote-walking' or '',
					s_Shooting, s_Attacking, s_NoShoot))
			end
		end
		-- what vehicle entities exist at all (fun-bots only lists the ones its table knows: RealityMod's may not be)
		if not self.m_VehiclesListed then
			local s_Iterator = EntityManager:GetIterator('ServerVehicleEntity')
			local s_Entity = s_Iterator:Next()
			local s_Count = 0
			while s_Entity ~= nil and s_Count < 60 do
				s_Count = s_Count + 1
				local s_Ok, s_Line = pcall(function()
					local s_Controllable = ControllableEntity(s_Entity)
					local s_Name = '?'
					if s_Controllable.data ~= nil and s_Controllable.data:Is('VehicleEntityData') then
						s_Name = tostring(VehicleEntityData(s_Controllable.data).nameSid) .. ' ' .. tostring(VehicleEntityData(s_Controllable.data).controllableType)
					end
					local s_Pos = s_Controllable.transform.trans
					return string.format('%s seats %d at (%d, %d) known %s', s_Name, s_Controllable.entryCount, math.floor(s_Pos.x), math.floor(s_Pos.z),
						tostring(m_Vehicles:GetVehicleByEntity(s_Controllable) ~= nil))
				end)
				m_Logger:Write('vehicle entity: ' .. (s_Ok and s_Line or ('error ' .. tostring(s_Line))))
				s_Entity = s_Iterator:Next()
			end
			m_Logger:Write(string.format('vehicle entities: %d', s_Count))
			if s_Count > 0 then self.m_VehiclesListed = true end
		end
		-- vehicles the squads could take, per team: how many fun-bots knows of, and the nearest to a leader
		if g_GameDirector ~= nil then
			for l_Team = 1, 2 do
				local s_List = {}
				local s_It = EntityManager:GetIterator('ServerVehicleEntity')
				local s_E = s_It:Next()
				while s_E ~= nil do
					local s_Ok, s_C = pcall(function() return ControllableEntity(s_E) end)
					if s_Ok and s_C.entryCount >= 2 then s_List[#s_List + 1] = s_C end
					s_E = s_It:Next()
				end
				local s_Nearest = nil
				for _, l_State in pairs(self.m_Squads) do
					if l_State.Team == l_Team and l_State.LeaderId ~= nil then
						local s_Leader = m_BotManager:GetBotById(l_State.LeaderId)
						if s_Leader ~= nil and s_Leader.m_Player ~= nil and s_Leader.m_Player.soldier ~= nil then
							for _, l_Entity in ipairs(s_List) do
								local s_Ok, s_D = pcall(function() return l_Entity.transform.trans:Distance(s_Leader.m_Player.soldier.worldTransform.trans) end)
								if s_Ok and (s_Nearest == nil or s_D < s_Nearest) then s_Nearest = s_D end
							end
						end
					end
				end
				m_Logger:Write(string.format('vehicles team %d: %d spawnable, nearest to a leader %s m', l_Team, #s_List, s_Nearest and tostring(math.floor(s_Nearest)) or '-'))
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

SquadLeaderAI._IsTransportName = _IsTransportName -- for tests
SquadLeaderAI._Standoff = _Standoff
SquadLeaderAI.ARMOUR_STANDOFF = ARMOUR_STANDOFF

return g_SquadLeaderAI
