---@class CommanderAI
---@overload fun():CommanderAI
CommanderAI = class('CommanderAI')

-- The commander of a team that has no human commander: plans the Advance & Secure lane from RealityMod's own
-- state (RMCommander:RMState, once a second) and gives the squads their objectives.
--
--   PreGame            everybody holds in main (RM teleports humans back; bots would wander into the enemy
--                      main and die to the out-of-bounds timer)
--   InGame             the lane: the flag the team can attack now (active for it, not its own) gets most
--                      squads; the own flag the enemy can attack gets the defenders; with enough squads one
--                      runs logistics: a FOB between the defended and the attacked flag, built from supplies
--                      carried from main
--   after the round    hold
--
-- Orders go through the database (RMCommander:AutoOrder -> bridge -> bot_order -> executor), so the browser
-- shows the AI's plan like a human's; the executor hands an automatic order to the SquadLeaderAI. A human
-- order for a team (seen as a non-auto order) silences the AI for that team for HUMAN_YIELD seconds.

---@type Logger
local m_Logger = Logger('CommanderAI', true)
---@type BotManager
local m_BotManager = require('BotManager')
---@type Utilities
local m_Utilities = require('__shared/Utilities')

local PLAN_INTERVAL = 8.0     -- seconds between plans
local HUMAN_YIELD = 150.0     -- seconds the AI stays out of a team after a human order
local REISSUE = 240.0         -- seconds after which a squad's standing objective is sent again (respawned bots)
local ATTACK_SHARE = 0.6      -- share of the squads that attack
local FOB_BEHIND = 140.0      -- metres behind the attacked flag (towards the defended one) for a FOB
local FOB_MIN_SQUADS = 4      -- squads needed before one runs logistics
local ARMOUR_MIN_SQUADS = 3   -- squads needed before one becomes an armour crew
local ARMOUR_SQUADS = 2       -- armour crews per team at most (one key each: the IFV and the tank)

function CommanderAI:__init()
	self.m_State = nil
	self.m_StateAt = -1000.0
	self.m_Human = { [1] = -1000.0, [2] = -1000.0 }
	self.m_Next = 0.0
	self.m_Plan = {}        -- "team:squad" -> { kind, x, y, z, ref, at }
	self.m_Enabled = true
	Events:Subscribe('RMCommander:RMState', self, self.OnRMState)
	Events:Subscribe('RMCommander:Order', self, self.OnOrder)
	Events:Subscribe('RMCommander:SquadReport', self, self.OnSquadReport)
	self.m_Support = {}     -- "team:squad" -> until (a defending squad sent to support a contact)
	Events:Subscribe('UpdateManager:Update', self, function(p_Self, p_DeltaTime, p_Pass)
		if p_Pass == UpdatePass.UpdatePass_PostFrame then p_Self:OnEngineUpdate(p_DeltaTime) end
	end)
	Events:Subscribe('Level:Destroy', self, function(p_Self) p_Self.m_Plan = {}; p_Self.m_State = nil end)
end

function CommanderAI:OnRMState(p_State)
	self.m_State = p_State
	self.m_StateAt = m_Utilities:GetTime()
end

---Kits of the players as RealityMod reports them (playerId -> kit name).
function CommanderAI:Kits()
	return self.m_State and self.m_State.kits or {}
end

function CommanderAI:OnOrder(p_Order)
	if p_Order == nil or p_Order.auto then return end
	local s_Team = math.tointeger(tonumber(p_Order.team) or 0) or 0
	if s_Team == 1 or s_Team == 2 then
		if m_Utilities:GetTime() - self.m_Human[s_Team] > HUMAN_YIELD then
			m_Logger:Write('team ' .. s_Team .. ': a human commander gives orders, the AI stands back')
		end
		self.m_Human[s_Team] = m_Utilities:GetTime()
	end
end

local SUPPORT_RANGE = 220.0   -- metres: a defending squad this close to a contact goes to help
local SUPPORT_TIME = 90.0     -- seconds it stays on that before the plan takes it back

---A squad leader reports: on 'contact' the nearest defending squad of the team within SUPPORT_RANGE that is
---not busy itself attacks the contact position for SUPPORT_TIME (mutual support between squads).
function CommanderAI:OnSquadReport(p_Team, p_Squad, p_Kind, p_Text, p_X, p_Y, p_Z)
	if p_Kind ~= 'contact' or not self.m_Enabled then return end
	local s_Team = math.tointeger(tonumber(p_Team) or 0) or 0
	local s_Squad = math.tointeger(tonumber(p_Squad) or 0) or 0
	if (s_Team ~= 1 and s_Team ~= 2) or p_X == nil then return end
	local s_Now = m_Utilities:GetTime()
	if s_Now - self.m_Human[s_Team] <= HUMAN_YIELD then return end
	local s_Best, s_BestDistance = nil, SUPPORT_RANGE
	for l_Key, l_Plan in pairs(self.m_Plan) do
		local s_PlanTeam, s_PlanSquad = l_Key:match('^(%d+):(%d+)$')
		s_PlanTeam, s_PlanSquad = tonumber(s_PlanTeam), tonumber(s_PlanSquad)
		if s_PlanTeam == s_Team and s_PlanSquad ~= s_Squad and l_Plan.kind == 'defend' and (self.m_Support[l_Key] or 0) < s_Now then
			local s_Leader = nil
			for _, l_Bot in ipairs(m_BotManager:GetBots(s_Team)) do
				if l_Bot.m_Player and l_Bot.m_Player.squadId == s_PlanSquad and l_Bot.m_Player.soldier ~= nil then s_Leader = l_Bot break end
			end
			if s_Leader ~= nil then
				local s_Pos = s_Leader.m_Player.soldier.worldTransform.trans
				local s_D = math.sqrt((s_Pos.x - p_X) ^ 2 + (s_Pos.z - p_Z) ^ 2)
				if s_D < s_BestDistance then s_Best, s_BestDistance = l_Key, s_D end
			end
		end
	end
	if s_Best == nil then return end
	local s_SupportSquad = tonumber(s_Best:match(':(%d+)$'))
	self.m_Support[s_Best] = s_Now + SUPPORT_TIME
	self.m_Plan[s_Best] = nil -- so _Assign sends it
	self:_Assign(s_Team, s_SupportSquad, 'attack', p_X, p_Y, p_Z, 'support ' .. tostring(s_Squad), s_Now)
	m_Logger:Write(string.format('team %d: squad %d supports squad %d in contact %d m away', s_Team, s_SupportSquad, s_Squad, math.floor(s_BestDistance)))
end

-- ─── the lane ───────────────────────────────────────────────────────────────

local function _Num(p_V) return math.tointeger(tonumber(p_V) or 0) or 0 end

---The flags in lane order, from team 1's end to team 2's end (next pointers), plus a map by id.
local function _Lane(p_Flags)
	local s_ById, s_Pointed = {}, {}
	for _, l_Flag in ipairs(p_Flags) do
		s_ById[_Num(l_Flag.id)] = l_Flag
		for _, l_Next in ipairs(l_Flag.next or {}) do s_Pointed[_Num(l_Next)] = true end
	end
	local s_Order = {}
	local s_Cur = nil
	for _, l_Flag in ipairs(p_Flags) do
		if not s_Pointed[_Num(l_Flag.id)] then s_Cur = l_Flag break end
	end
	local s_Seen = {}
	while s_Cur ~= nil and not s_Seen[_Num(s_Cur.id)] do
		s_Seen[_Num(s_Cur.id)] = true
		s_Order[#s_Order + 1] = s_Cur
		local s_NextId = s_Cur.next and s_Cur.next[1]
		s_Cur = s_NextId and s_ById[_Num(s_NextId)] or nil
	end
	for _, l_Flag in ipairs(p_Flags) do
		if not s_Seen[_Num(l_Flag.id)] then s_Order[#s_Order + 1] = l_Flag end
	end
	return s_Order
end

---What a team should attack and defend right now.
---@return table|nil attack flag, table|nil defend flag
local function _Targets(p_Team, p_Lane)
	local s_Enemy = p_Team == 1 and 2 or 1
	local s_Attack, s_Defend = nil, nil
	for _, l_Flag in ipairs(p_Lane) do
		local s_Owner = _Num(l_Flag.owner)
		local s_ActiveMe = p_Team == 1 and l_Flag.active1 or l_Flag.active2
		local s_ActiveEnemy = s_Enemy == 1 and l_Flag.active1 or l_Flag.active2
		if s_Attack == nil and s_Owner ~= p_Team and s_ActiveMe then s_Attack = l_Flag end
		if s_Owner == p_Team and s_ActiveEnemy then s_Defend = l_Flag end
	end
	if s_Defend == nil then
		-- no own flag under threat: the own flag nearest the front (last own flag in lane order from our side)
		local s_Own = {}
		for _, l_Flag in ipairs(p_Lane) do if _Num(l_Flag.owner) == p_Team then s_Own[#s_Own + 1] = l_Flag end end
		if #s_Own > 0 then s_Defend = p_Team == 1 and s_Own[#s_Own] or s_Own[1] end
	end
	return s_Attack, s_Defend
end

local function _Squads(p_Team)
	local s_Ids, s_Seen = {}, {}
	for _, l_Bot in ipairs(m_BotManager:GetBots(p_Team)) do
		local s_Squad = l_Bot.m_Player and l_Bot.m_Player.squadId or 0
		if s_Squad > 0 and not s_Seen[s_Squad] then s_Seen[s_Squad] = true; s_Ids[#s_Ids + 1] = s_Squad end
	end
	table.sort(s_Ids)
	return s_Ids
end

local function _Base(p_State, p_Team)
	for _, l_Base in ipairs(p_State.bases or {}) do
		if _Num(l_Base.team) == p_Team then return l_Base end
	end
	return nil
end

-- ─── planning ───────────────────────────────────────────────────────────────

---The vehicle keys of a team as RealityMod publishes them: { name, squad (0 = free), icon }.
local function _Keys(p_State, p_Team)
	local s_List = {}
	for _, l_Key in ipairs((p_State and p_State.keys) or {}) do
		if _Num(l_Key.team) == p_Team then s_List[#s_List + 1] = l_Key end
	end
	return s_List
end

---Which squads crew armour and in what: a squad already holding a key keeps it; otherwise the last squads
---(highest ids, before logistics) take the free keys, tanks first. Needs ARMOUR_MIN_SQUADS squads so infantry
---remains. Returns squadId -> vehicle name.
function CommanderAI._ArmourPlan(p_Keys, p_Squads, p_LogisticsSquad)
	local s_Plan, s_Count = {}, 0
	-- one crew from three squads, two from five: infantry must remain the larger part
	local s_Cap = math.min(ARMOUR_SQUADS, math.max(0, (#p_Squads - 1) // 2))
	local s_IsSquad = {}
	for _, l_Squad in ipairs(p_Squads) do s_IsSquad[l_Squad] = true end
	for _, l_Key in ipairs(p_Keys) do
		local s_Holder = _Num(l_Key.squad)
		if s_Holder > 0 and s_IsSquad[s_Holder] and s_Plan[s_Holder] == nil and s_Count < s_Cap then
			s_Plan[s_Holder] = l_Key.name
			s_Count = s_Count + 1
		end
	end
	if #p_Squads < ARMOUR_MIN_SQUADS then return s_Plan end
	local s_Free = {}
	for _, l_Key in ipairs(p_Keys) do
		if _Num(l_Key.squad) == 0 then s_Free[#s_Free + 1] = l_Key end
	end
	-- tanks first (RM's icon for a tank), then the rest in the published order
	table.sort(s_Free, function(p_A, p_B)
		local s_A = (VehicleIconType ~= nil and _Num(p_A.icon) == VehicleIconType.Tank) and 0 or 1
		local s_B = (VehicleIconType ~= nil and _Num(p_B.icon) == VehicleIconType.Tank) and 0 or 1
		return s_A < s_B
	end)
	local s_Candidates = {}
	for l_Index = #p_Squads, 1, -1 do
		local s_Squad = p_Squads[l_Index]
		if s_Squad ~= p_LogisticsSquad and s_Plan[s_Squad] == nil then s_Candidates[#s_Candidates + 1] = s_Squad end
	end
	local s_Next = 1
	for _, l_Key in ipairs(s_Free) do
		if s_Count >= s_Cap or s_Candidates[s_Next] == nil then break end
		s_Plan[s_Candidates[s_Next]] = l_Key.name
		s_Next = s_Next + 1
		s_Count = s_Count + 1
	end
	return s_Plan
end

function CommanderAI:_Assign(p_Team, p_Squad, p_Kind, p_X, p_Y, p_Z, p_Ref, p_Now, p_Armour)
	-- a squad with a human squad leader takes that human's orders (SL markers), not the AI's
	if g_SquadLeaderAI ~= nil and g_SquadLeaderAI.IsHumanLed ~= nil and g_SquadLeaderAI:IsHumanLed(p_Team, p_Squad) then return end
	local s_Key = p_Team .. ':' .. p_Squad
	local s_Old = self.m_Plan[s_Key]
	if s_Old ~= nil and s_Old.kind == p_Kind and math.abs(s_Old.x - p_X) < 3 and math.abs(s_Old.z - p_Z) < 3
		and s_Old.armour == p_Armour and p_Now - s_Old.at < REISSUE then
		return
	end
	self.m_Plan[s_Key] = { kind = p_Kind, x = p_X, y = p_Y, z = p_Z, ref = p_Ref, at = p_Now, armour = p_Armour }
	-- the squad leader AI gets it at once; the database copy (for the browser and the status flow) follows
	if g_SquadLeaderAI ~= nil then
		g_SquadLeaderAI:SetObjective(p_Team, p_Squad, { kind = p_Kind, x = p_X, y = p_Y, z = p_Z, ref = p_Ref, armour = p_Armour })
	end
	Events:Dispatch('RMCommander:AutoOrder', {
		team = p_Team, targetKind = 'squad', targetId = p_Squad,
		kind = (p_Kind == 'fob') and 'defend' or p_Kind, x = p_X, y = p_Y, z = p_Z,
		targetRef = (p_Kind == 'fob') and ('FOB ' .. tostring(p_Ref)) or tostring(p_Ref or ''),
	})
end

function CommanderAI:_PlanTeam(p_Team, p_Now)
	local s_State = self.m_State
	local s_Round = s_State.round and tostring(s_State.round.state) or ''
	local s_Squads = _Squads(p_Team)
	if #s_Squads == 0 then return end
	local s_Base = _Base(s_State, p_Team)

	if s_Round ~= 'InGame' then
		-- hold in main (PreGame) or where they are (after the round)
		for _, l_Squad in ipairs(s_Squads) do
			local s_X, s_Y, s_Z = 0, 0, 0
			if s_Base ~= nil then s_X, s_Y, s_Z = s_Base.x, s_Base.y, s_Base.z end
			self:_Assign(p_Team, l_Squad, 'hold', s_X, s_Y, s_Z, s_Round, p_Now)
		end
		return
	end

	local s_Lane = _Lane(s_State.flags or {})
	local s_Attack, s_Defend = _Targets(p_Team, s_Lane)
	local s_Count = #s_Squads
	local s_Attackers = s_Attack and math.max(1, math.floor(s_Count * ATTACK_SHARE + 0.5)) or 0
	if s_Attack and s_Defend and s_Count >= 2 then s_Attackers = math.min(s_Attackers, s_Count - 1) end
	local s_Logistics = (s_Count >= FOB_MIN_SQUADS and s_Attack ~= nil and s_Defend ~= nil) and 1 or 0
	-- a FOB only where none of ours stands already near the front
	if s_Logistics == 1 then
		for _, l_Fob in ipairs(s_State.fobs or {}) do
			if _Num(l_Fob.team) == p_Team and s_Attack ~= nil
				and math.sqrt((l_Fob.x - s_Attack.x) ^ 2 + (l_Fob.z - s_Attack.z) ^ 2) < FOB_BEHIND * 1.6 then
				s_Logistics = 0
			end
		end
	end

	-- armour crews: the last squads take the team's keys (tanks first) and attack mounted
	local s_Armour = CommanderAI._ArmourPlan(_Keys(s_State, p_Team), s_Squads, s_Logistics == 1 and s_Squads[s_Count] or nil)
	local s_Index = 0
	for _, l_Squad in ipairs(s_Squads) do
		s_Index = s_Index + 1
		if (self.m_Support[p_Team .. ':' .. l_Squad] or 0) > p_Now then
			-- on a support task: the plan leaves it alone until that runs out
		elseif s_Armour[l_Squad] ~= nil and (s_Attack ~= nil or s_Defend ~= nil) then
			local s_Where = s_Attack or s_Defend
			self:_Assign(p_Team, l_Squad, s_Attack ~= nil and 'attack' or 'defend', s_Where.x, s_Where.y, s_Where.z, s_Where.name, p_Now, s_Armour[l_Squad])
		elseif s_Logistics == 1 and s_Index == s_Count then
			-- the last squad: logistics. The FOB site lies on the line defend -> attack, FOB_BEHIND short of the attack
			local s_Dx, s_Dz = s_Attack.x - s_Defend.x, s_Attack.z - s_Defend.z
			local s_Len = math.max(1.0, math.sqrt(s_Dx * s_Dx + s_Dz * s_Dz))
			local s_Back = math.min(s_Len * 0.5, FOB_BEHIND)
			local s_X = s_Attack.x - s_Dx / s_Len * s_Back
			local s_Z = s_Attack.z - s_Dz / s_Len * s_Back
			local s_Y = (s_Attack.y + s_Defend.y) / 2 -- the ground is found on the way (route end + raycast)
			self:_Assign(p_Team, l_Squad, 'fob', s_X, s_Y, s_Z, s_Attack.name, p_Now)
		elseif s_Attack ~= nil and s_Index <= s_Attackers then
			self:_Assign(p_Team, l_Squad, 'attack', s_Attack.x, s_Attack.y, s_Attack.z, s_Attack.name, p_Now)
		elseif s_Defend ~= nil then
			self:_Assign(p_Team, l_Squad, 'defend', s_Defend.x, s_Defend.y, s_Defend.z, s_Defend.name, p_Now)
		elseif s_Attack ~= nil then
			self:_Assign(p_Team, l_Squad, 'attack', s_Attack.x, s_Attack.y, s_Attack.z, s_Attack.name, p_Now)
		elseif s_Base ~= nil then
			self:_Assign(p_Team, l_Squad, 'defend', s_Base.x, s_Base.y, s_Base.z, s_Base.name, p_Now)
		end
	end
end

function CommanderAI:OnEngineUpdate(p_DeltaTime)
	local s_Now = m_Utilities:GetTime()
	if s_Now < self.m_Next or not self.m_Enabled then return end
	self.m_Next = s_Now + PLAN_INTERVAL
	if self.m_State == nil or s_Now - self.m_StateAt > 5.0 then return end
	for l_Team = 1, 2 do
		if s_Now - self.m_Human[l_Team] > HUMAN_YIELD then
			local s_Ok, s_Error = pcall(self._PlanTeam, self, l_Team, s_Now)
			if not s_Ok then m_Logger:Error('team ' .. l_Team .. ': ' .. tostring(s_Error)) end
		end
	end
end

if g_CommanderAI == nil then
	---@type CommanderAI
	g_CommanderAI = CommanderAI()
end

return g_CommanderAI
