-- Suppression: a 0-1 value per bot for the fire it is taking (the squad-tactics research, suppression model and
-- step 4). Bots only; humans get nothing added.
--
-- Sources, chosen to need no per-bullet hook (the research warns per-impact hooks may bring back the engine
-- freezes; a bullet hook can come later, measured):
--   being fired at     +FIRED_AT per second for every enemy bot whose target it is, within FIRED_AT_RANGE
--   being hit          +HIT once per damage event (BotManager:OnSoldierDamage calls Suppression:OnHit)
-- It decays by DECAY per second, twice as fast once nobody has fired at the bot for QUIET seconds.
--
-- Effects (read by the bot code):
--   aim       the situational aim error scales by (1 + 2 * suppression)      Bot:GetAimErrorScale
--   pinned    suppression >= PINNED held for PINNED_TIME: the bot crouches when it fights, and does not leave its
--             spot on a squad manoeuvre (flank, assault, move up); moving to cover is still allowed
--             Bot:UpdateShootMovement, Bot:ShouldPushWhileShooting
-- A line every REPORT seconds says how many bots are suppressed and pinned.

---@type BotManager
local m_BotManager = require('BotManager')
---@type Logger
local m_Logger = Logger('Suppression', true)

local INTERVAL = 0.25        -- seconds between updates
local FIRED_AT = 0.12        -- per second per enemy bot firing at the bot
local FIRED_AT_RANGE = 200.0 -- metres: farther shooters do not count
local HIT = 0.4              -- per hit
local DECAY = 0.1            -- per second
local QUIET = 2.0            -- seconds without incoming fire before the decay doubles
local SUPPRESSED = 0.4
local PINNED = 0.8
local PINNED_TIME = 3.0      -- seconds above PINNED before the bot counts as pinned
local REPORT = 30.0

local Suppression = class('Suppression')

function Suppression:__init()
	self.m_Timer, self.m_ReportTimer = 0.0, 0.0
	self.m_Stats = { Samples = 0, Suppressed = 0, Pinned = 0, Hits = 0 }
	Events:Subscribe('Engine:Update', self, self.OnEngineUpdate)
end

---A bot took damage.
---@param p_Bot Bot
function Suppression:OnHit(p_Bot)
	p_Bot.m_Suppression = math.min(1.0, (p_Bot.m_Suppression or 0.0) + HIT)
	p_Bot.m_SuppressedAt = 0.0
	self.m_Stats.Hits = self.m_Stats.Hits + 1
end

---One step for every bot: dt seconds. Pure Lua over the bots' targets, no engine queries besides positions.
---@param p_Bots Bot[]
---@param p_DeltaTime number
function Suppression:Step(p_Bots, p_DeltaTime)
	local s_FiredAt = {} -- player id -> enemy bots firing at it
	for _, l_Bot in ipairs(p_Bots) do
		local s_Target = l_Bot._ShootPlayer
		local s_Soldier = l_Bot.m_Player and l_Bot.m_Player.soldier
		if s_Target ~= nil and s_Soldier ~= nil and s_Target.soldier ~= nil and s_Target.teamId ~= l_Bot.m_Player.teamId
			and s_Soldier.worldTransform.trans:Distance(s_Target.soldier.worldTransform.trans) <= FIRED_AT_RANGE then
			s_FiredAt[s_Target.id] = (s_FiredAt[s_Target.id] or 0) + 1
		end
	end
	for _, l_Bot in ipairs(p_Bots) do
		local s_Player = l_Bot.m_Player
		if s_Player == nil or s_Player.soldier == nil then
			l_Bot.m_Suppression, l_Bot.m_PinnedFor, l_Bot.m_Pinned = 0.0, 0.0, false
		else
			local s_S = l_Bot.m_Suppression or 0.0
			local s_Count = s_FiredAt[s_Player.id] or 0
			l_Bot.m_SuppressedAt = s_Count > 0 and 0.0 or ((l_Bot.m_SuppressedAt or QUIET) + p_DeltaTime)
			local s_Decay = DECAY * ((l_Bot.m_SuppressedAt > QUIET) and 2.0 or 1.0)
			s_S = math.max(0.0, math.min(1.0, s_S + (FIRED_AT * s_Count - s_Decay) * p_DeltaTime))
			l_Bot.m_Suppression = s_S
			l_Bot.m_PinnedFor = s_S >= PINNED and ((l_Bot.m_PinnedFor or 0.0) + p_DeltaTime) or 0.0
			l_Bot.m_Pinned = l_Bot.m_PinnedFor >= PINNED_TIME
		end
	end
end

function Suppression:OnEngineUpdate(p_DeltaTime)
	self.m_Timer = self.m_Timer + p_DeltaTime
	if self.m_Timer < INTERVAL then return end
	local s_Dt = self.m_Timer
	self.m_Timer = 0.0
	local s_Bots = m_BotManager:GetBots()
	self:Step(s_Bots, s_Dt)
	local s_Stats = self.m_Stats
	for _, l_Bot in ipairs(s_Bots) do
		if l_Bot.m_Player ~= nil and l_Bot.m_Player.soldier ~= nil then
			s_Stats.Samples = s_Stats.Samples + 1
			if (l_Bot.m_Suppression or 0) >= SUPPRESSED then s_Stats.Suppressed = s_Stats.Suppressed + 1 end
			if l_Bot.m_Pinned then s_Stats.Pinned = s_Stats.Pinned + 1 end
		end
	end
	self.m_ReportTimer = self.m_ReportTimer + s_Dt
	if self.m_ReportTimer >= REPORT then
		self.m_ReportTimer = 0.0
		local s_N = math.max(1, s_Stats.Samples)
		m_Logger:Write(string.format('suppression: %.1f%% of alive bot-time suppressed, %.1f%% pinned, %d hits in %d s',
			100.0 * s_Stats.Suppressed / s_N, 100.0 * s_Stats.Pinned / s_N, s_Stats.Hits, math.floor(REPORT)))
		self.m_Stats = { Samples = 0, Suppressed = 0, Pinned = 0, Hits = 0 }
	end
end

---@param p_Bot Bot|nil
---@return boolean
function Suppression.IsPinned(p_Bot)
	return p_Bot ~= nil and p_Bot.m_Pinned == true
end

if g_Suppression == nil then
	g_Suppression = Suppression()
end

return g_Suppression
