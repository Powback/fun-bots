-- ClockProbe: which clocks follow vu.TimeScale. A line every REPORT seconds of the fun-bots clock (Utilities:GetTime,
-- from SharedUtils:GetTimeNS) with how far each source advanced: the summed Engine:Update deltaTime, the summed
-- UpdateManager PostFrame deltaTime, SharedUtils:GetTime and Utilities:GetTime. At timescale 1 all agree; at 2 the
-- ones that follow game time advance twice as far as the wall-clock ones. Bots must run on game time to behave the
-- same at any timescale.

---@type Logger
local m_Logger = Logger('ClockProbe', true)
---@type Utilities
local m_Utilities = require('__shared/Utilities')

local REPORT = 60.0

local ClockProbe = class('ClockProbe')

function ClockProbe:__init()
	self.m_Engine, self.m_Pass = 0.0, 0.0
	self.m_StartFb = m_Utilities:GetWallTime()
	self.m_StartShared = SharedUtils:GetTime()
	self.m_StartGame = m_Utilities:GetTime()
	Events:Subscribe('Engine:Update', self, function(p_Self, p_DeltaTime) p_Self.m_Engine = p_Self.m_Engine + p_DeltaTime end)
	Events:Subscribe('UpdateManager:Update', self, function(p_Self, p_DeltaTime, p_Pass)
		if p_Pass == UpdatePass.UpdatePass_PostFrame then
			p_Self.m_Pass = p_Self.m_Pass + p_DeltaTime
			p_Self:Check()
		end
	end)
end

function ClockProbe:Check()
	local s_Fb = m_Utilities:GetWallTime() - self.m_StartFb
	if s_Fb < REPORT then return end
	local s_Shared = SharedUtils:GetTime() - self.m_StartShared
	local s_Game = m_Utilities:GetTime() - self.m_StartGame
	m_Logger:Write(string.format('clocks over %.1f s of wall time: Engine:Update dt %.1f, PostFrame dt %.1f, SharedUtils:GetTime %.1f, game clock %.1f',
		s_Fb, self.m_Engine, self.m_Pass, s_Shared, s_Game))
	self.m_Engine, self.m_Pass = 0.0, 0.0
	self.m_StartFb = m_Utilities:GetWallTime()
	self.m_StartShared = SharedUtils:GetTime()
	self.m_StartGame = m_Utilities:GetTime()
end

if g_ClockProbe == nil then
	g_ClockProbe = ClockProbe()
end

return g_ClockProbe
