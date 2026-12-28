-- BotDebugPublisher: each bot's route, target point, command and shoot target, for another mod's debug view.
-- Why: another VU mod has its own Lua VM, so it cannot read a bot's _FollowWayPoints / _TargetPoint /
-- _RemoteWalk / _ShootPlayerId. This hands them over on an event, and ONLY while that mod asks for them,
-- so a normal round pays nothing. Part of the cross-mod API (PluginManager).
--
--   mod -> fun-bots   Events:Dispatch('FunBots:DebugMode', routes, targets)
--                       routes  = true: publish every bot's route
--                       targets = true: publish who each bot is shooting at / tracking
--   fun-bots -> mod   Events:Dispatch('FunBots:BotDebug', rows)        2 Hz while anything is on
--                       rows = { { p = playerId, s = shootPlayerId|0, c = commandTag|'',   -- 'cmd<id>' (BotCommands)
--                                  t = { x, y, z }|nil,              -- _TargetPoint.Position
--                                  w = { x1, y1, z1, x2, ... } }, ... } -- _FollowWayPoints[1..40]
--
-- The mod re-sends DebugMode every few seconds while it wants data, so a fun-bots restart or a
-- lost event turns the stream back on, and a mod that went away turns it off (TIMEOUT below).
-- Reads only; touches no bot state.

---@type BotManager
local m_BotManager = require('BotManager')

local INTERVAL = 0.5     -- seconds between two publications
local MAX_POINTS = 40    -- route points per bot
local TIMEOUT = 15.0     -- seconds without a DebugMode from the mod -> stop

local BotDebugPublisher = class('BotDebugPublisher')

function BotDebugPublisher:__init()
	self.m_Routes, self.m_Targets = false, false
	self.m_Timer, self.m_Age = 0.0, 0.0
	Events:Subscribe('FunBots:DebugMode', self, self.OnMode)
	Events:Subscribe('Engine:Update', self, self.OnEngineUpdate)
end

function BotDebugPublisher:OnMode(p_Routes, p_Targets)
	self.m_Routes, self.m_Targets = p_Routes == true, p_Targets == true
	self.m_Age = 0.0
end

local function _R(p_N) return math.floor(p_N * 10 + 0.5) / 10 end -- 10 cm is plenty for a line on a map

function BotDebugPublisher:OnEngineUpdate(p_DeltaTime)
	if not (self.m_Routes or self.m_Targets) then return end
	self.m_Age = self.m_Age + p_DeltaTime
	if self.m_Age > TIMEOUT then self.m_Routes, self.m_Targets = false, false; return end
	self.m_Timer = self.m_Timer + p_DeltaTime
	if self.m_Timer < INTERVAL then return end
	self.m_Timer = 0.0

	local s_Rows = {}
	for _, l_Bot in ipairs(m_BotManager:GetBots()) do
		local s_Player = l_Bot.m_Player
		if s_Player ~= nil and s_Player.soldier ~= nil then
			local s_Row = { p = s_Player.id, s = 0, c = '' }
			if self.m_Targets and l_Bot._ShootPlayer ~= nil and l_Bot._ShootPlayer.id ~= nil then
				s_Row.s = l_Bot._ShootPlayer.id
			end
			if self.m_Routes then
				local s_Target = l_Bot._TargetPoint
				if type(s_Target) == 'table' and s_Target.Position ~= nil then
					s_Row.t = { _R(s_Target.Position.x), _R(s_Target.Position.y), _R(s_Target.Position.z) }
				end
				local s_Walk = l_Bot._RemoteWalk
				if type(s_Walk) == 'table' and s_Walk.CommandId ~= nil then s_Row.c = tostring(s_Walk.CommandId) end
				local s_Points = l_Bot._FollowWayPoints
				if type(s_Points) == 'table' and #s_Points > 0 then
					local s_Flat = {}
					for i = 1, math.min(#s_Points, MAX_POINTS) do
						local s_Pos = s_Points[i].Position
						if s_Pos ~= nil then
							s_Flat[#s_Flat + 1] = _R(s_Pos.x); s_Flat[#s_Flat + 1] = _R(s_Pos.y); s_Flat[#s_Flat + 1] = _R(s_Pos.z)
						end
					end
					s_Row.w = s_Flat
				end
			end
			s_Rows[#s_Rows + 1] = s_Row
		end
	end
	-- Nothing to say, and above all not while a map loads: an event to other mods waits for each mod's lock, the loading
	-- thread holds one of them and wants ours, and the server hangs for good (28 December 2026).
	if #s_Rows == 0 then return end
	Events:Dispatch('FunBots:BotDebug', s_Rows)
end

return BotDebugPublisher()
