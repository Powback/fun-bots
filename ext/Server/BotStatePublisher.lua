-- BotStatePublisher: a small per-bot state sample (what the bot is doing, how it moves, whom it fights), for another
-- mod that steers bots from outside (a squad AI, a commander) and needs to know WHY a bot is where it is.
-- Why: another VU mod has its own Lua VM, so it cannot read a bot's m_ActiveState / _FollowTargetPlayer /
-- _FollowWayPoints / _ShootPlayer. This hands them over on an event, ONLY while a mod asks for them, so a normal
-- round pays nothing. Part of the cross-mod API (PluginManager). Reads only; touches no bot state.
--
--   mod -> fun-bots   Events:Dispatch('FunBots:BotStateMode', seconds)
--                       seconds > 0: publish a sample every that many seconds (at least MIN_INTERVAL); 0: stop.
--                       Renew it at least every TIMEOUT s while you want samples (a fun-bots restart or a lost
--                       event turns the stream back on, a mod that went away turns it off). With several mods
--                       asking, the shortest interval wins.
--   fun-bots -> mod   Events:Dispatch('FunBots:BotState', text)   text = json.encode(rows), see BotDebugPublisher
--                       rows = { { p   = playerId,
--                                  st  = state name: 'Moving' | 'Attacking' | 'Idle' | 'InVehicleMoving' | ...
--                                  mv  = how it moves: 'follow' (a player's trail) | 'command' (a FunBots:Command
--                                        route) | 'path' (fun-bots' own paths/objectives) | 'vehicle'
--                                  f   = playerId it follows, 0 if none
--                                  n   = way-points left (follow trail or command route), 0 if none
--                                  sp  = speed mode of the current way-point (BotMoveSpeeds: 0 none, 3 normal,
--                                        4 sprint, ...)
--                                  v   = horizontal speed m/s (rounded to 0.1)
--                                  s   = playerId it shoots at / tracks, 0 if none
--                                  sup = suppression 0..1 (Suppression.lua; 0.4 and up: under effective fire)
--                                  stk = seconds without progress (fun-bots' stuck timer, 0.1)
--                                  c   = command tag 'cmd<id>' (BotCommands) or '' }, ... }

---@type BotManager
local m_BotManager = require('BotManager')

local MIN_INTERVAL = 0.5 -- seconds: the fastest a mod may ask for
local TIMEOUT = 30.0     -- seconds without a BotStateMode renewal -> stop

local BotStatePublisher = class('BotStatePublisher')

function BotStatePublisher:__init()
	self.m_Interval = 0.0 -- 0 = off
	self.m_Timer, self.m_Age = 0.0, 0.0
	self.m_StateNames = nil
	Events:Subscribe('FunBots:BotStateMode', self, self.OnMode)
	Events:Subscribe('Engine:Update', self, self.OnEngineUpdate)
end

function BotStatePublisher:OnMode(p_Seconds)
	local s_Seconds = tonumber(p_Seconds) or 0
	if s_Seconds <= 0 then
		self.m_Interval = 0.0
		return
	end
	s_Seconds = math.max(MIN_INTERVAL, s_Seconds)
	-- several mods: the shortest interval asked for within the lease wins
	if self.m_Interval <= 0 or s_Seconds < self.m_Interval or self.m_Age > TIMEOUT / 2 then self.m_Interval = s_Seconds end
	self.m_Age = 0.0
end

-- JSON has no NaN and no infinity
local function _R(p_N) return (p_N ~= p_N or math.abs(p_N) == math.huge) and 0 or math.floor(p_N * 10 + 0.5) / 10 end

function BotStatePublisher:_StateName(p_State)
	if self.m_StateNames == nil then
		self.m_StateNames = {}
		if g_BotStates ~= nil then
			for l_Name, l_State in pairs(g_BotStates.States) do self.m_StateNames[l_State] = l_Name end
		end
	end
	return self.m_StateNames[p_State] or '?'
end

local function _Id(p_Player)
	return (p_Player ~= nil and p_Player.id ~= nil) and p_Player.id or 0
end

function BotStatePublisher:Row(p_Bot)
	local s_Player = p_Bot.m_Player
	local s_Soldier = s_Player.soldier
	local s_Row = { p = s_Player.id, st = self:_StateName(p_Bot.m_ActiveState), mv = 'path', f = 0, n = 0, sp = 0, v = 0,
		s = _Id(p_Bot._ShootPlayer), stk = _R(p_Bot._StuckTimer or 0), sup = _R(p_Bot.m_Suppression or 0), c = '' }
	if s_Player.controlledControllable ~= nil and not s_Player.controlledControllable:Is('ServerSoldierEntity') then
		s_Row.mv = 'vehicle'
	elseif p_Bot._FollowTargetPlayer ~= nil then
		s_Row.mv, s_Row.f = 'follow', _Id(p_Bot._FollowTargetPlayer)
	elseif p_Bot._RemoteWalk ~= nil then
		s_Row.mv = 'command'
	end
	local s_Walk = p_Bot._RemoteWalk
	if type(s_Walk) == 'table' and s_Walk.CommandId ~= nil then
		s_Row.c = tostring(s_Walk.CommandId)
	elseif p_Bot._CommandFollow ~= nil then
		s_Row.c = tostring(p_Bot._CommandFollow)
	end
	local s_Points = p_Bot._FollowWayPoints
	if s_Row.mv ~= 'path' and type(s_Points) == 'table' then s_Row.n = #s_Points end
	local s_Target = p_Bot._TargetPoint
	if type(s_Target) == 'table' and s_Target.SpeedMode ~= nil then s_Row.sp = s_Target.SpeedMode end
	local s_Ok, s_Velocity = pcall(function() return PhysicsEntity(s_Soldier).velocity end)
	if s_Ok and s_Velocity ~= nil then s_Row.v = _R(math.sqrt(s_Velocity.x ^ 2 + s_Velocity.z ^ 2)) end
	return s_Row
end

function BotStatePublisher:OnEngineUpdate(p_DeltaTime)
	if self.m_Interval <= 0 then return end
	self.m_Age = self.m_Age + p_DeltaTime
	if self.m_Age > TIMEOUT then self.m_Interval = 0.0; return end
	self.m_Timer = self.m_Timer + p_DeltaTime
	if self.m_Timer < self.m_Interval then return end
	self.m_Timer = 0.0

	local s_Rows = {}
	for _, l_Bot in ipairs(m_BotManager:GetBots()) do
		local s_Player = l_Bot.m_Player
		if s_Player ~= nil and s_Player.soldier ~= nil then
			local s_Ok, s_Row = pcall(self.Row, self, l_Bot)
			if s_Ok then s_Rows[#s_Rows + 1] = s_Row end
		end
	end
	-- Nothing to say, and above all not while a map loads: an event to other mods waits for each mod's lock, the loading
	-- thread holds one of them and wants ours, and the server hangs for good (28 December 2026).
	if #s_Rows == 0 then return end
	Events:Dispatch('FunBots:BotState', json.encode(s_Rows))
end

return BotStatePublisher()
