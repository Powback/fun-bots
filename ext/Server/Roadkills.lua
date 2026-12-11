-- Roadkills: soldiers killed by a vehicle, counted friendly (same team as the driver) and enemy, a line every
-- REPORT seconds. The measure for whether bot drivers run over their own infantry (VehicleMovement yields to
-- friendly soldiers in its path; this says whether that is enough).

---@type Logger
local m_Logger = Logger('Roadkills', true)

local REPORT = 60.0

local Roadkills = class('Roadkills')

function Roadkills:__init()
	self.m_Friendly, self.m_Enemy, self.m_Timer = 0, 0, 0.0
	self.m_TotalFriendly, self.m_TotalEnemy = 0, 0
	Events:Subscribe('Player:Killed', self, self.OnPlayerKilled)
	Events:Subscribe('Engine:Update', self, self.OnEngineUpdate)
end

function Roadkills:OnPlayerKilled(p_Player, p_Inflictor, p_Position, p_Weapon, p_IsRoadKill)
	if not p_IsRoadKill or p_Player == nil or p_Inflictor == nil then return end
	if p_Inflictor.teamId == p_Player.teamId and p_Inflictor.id ~= p_Player.id then
		self.m_Friendly = self.m_Friendly + 1
		self.m_TotalFriendly = self.m_TotalFriendly + 1
		m_Logger:Write(string.format('roadkill FRIENDLY: %s ran over %s (team %d)', tostring(p_Inflictor.name), tostring(p_Player.name), p_Player.teamId))
	elseif p_Inflictor.teamId ~= p_Player.teamId then
		self.m_Enemy = self.m_Enemy + 1
		self.m_TotalEnemy = self.m_TotalEnemy + 1
	end
end

function Roadkills:OnEngineUpdate(p_DeltaTime)
	self.m_Timer = self.m_Timer + p_DeltaTime
	if self.m_Timer < REPORT then return end
	self.m_Timer = 0.0
	m_Logger:Write(string.format('roadkills: friendly %d, enemy %d in %d s (round so far: friendly %d, enemy %d)',
		self.m_Friendly, self.m_Enemy, math.floor(REPORT), self.m_TotalFriendly, self.m_TotalEnemy))
	self.m_Friendly, self.m_Enemy = 0, 0
end

if g_Roadkills == nil then
	g_Roadkills = Roadkills()
end

return g_Roadkills
