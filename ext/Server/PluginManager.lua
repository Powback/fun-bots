---@class PluginManager
---@overload fun():PluginManager
PluginManager = class('PluginManager')

-- Extending fun-bots without forking it. Two ways in:
--
-- 1. In-process plugins: Lua code that runs inside fun-bots (its own Lua state) registers with
--    Register(name, plugin) and attaches to hooks with AddHook (CallHook / FilterHook / Notify below).
--    BotCommands is one (OnBotManagerPreUpdate).
--
-- 2. Another VU mod. Every mod has its own Lua state, so it can neither require() this file nor read a bot's
--    fields; it talks to fun-bots over Events (Events:Dispatch / Events:Subscribe work across mods; pass
--    numbers, strings, booleans and tables of them). The whole cross-mod API:
--
--    fun-bots -> mod
--      FunBots:Ready              ()                          fun-bots (re)loaded: send your setup again
--      FunBots:CommandStatus      (id, status, note)          BotCommands: 'executing' | 'done' | 'failed'
--      FunBots:BotCommand         (playerId, id)              a bot took command id (0: it is free again)
--      FunBots:SpawnRequested     (playerId, teamId, squadId) spawn this bot's soldier (while SpawnExternally holds)
--      FunBots:BotLoadout         (playerId, summary)         the weapons read back from that soldier
--      FunBots:BotDebug           (rows)                      BotDebugPublisher, while DebugMode is on
--      FunBots:BotState           (rows)                      BotStatePublisher, while BotStateMode is on: per bot
--                                                             its state, how it moves (follow/command/path/vehicle),
--                                                             whom it follows, way-points left, speed mode, speed,
--                                                             shoot target, suppression, stuck time (the fields are listed there)
--
--    mod -> fun-bots
--      FunBots:Command            (command)                   move (to cover, firing on the move)/hold/release/follow/
--                                                             covering fire of a squad or bot; enter/exit/drive a vehicle
--                                                             (BotCommands, VehicleCommands: the command table and
--                                                             its options are listed there)
--      FunBots:CommandCancel      (id)
--      FunBots:SpawnExternally    (owner, seconds)            for that long, new bot soldiers come from the mod:
--                                                             fun-bots creates the bot, sends SpawnRequested and
--                                                             adopts the soldier that appears. Renew it while it
--                                                             should hold; seconds = 0 ends it.
--      FunBots:SpawnResult        (playerId, ok, text)        the mod's answer to SpawnRequested; ok: fun-bots
--                                                             reads the real weapons back (launcher slot, gadgets)
--      FunBots:WeaponAliases      (table)                     asset leaf -> fun-bots weapon name, for that read
--      FunBots:VehicleSeats       (name, seats)               a mod that changes who sits where: seats[i] is the
--                                                             stock seat (1 = the driver) whose gun seat i has now,
--                                                             0: none. name = the vehicle's key in VehicleData
--      FunBots:SquadSize          (bots)                      a mod with bigger squads: bots per squad before the
--                                                             next one opens (Registry.BOT_SPAWN.SQUAD_SIZE)
--      FunBots:DebugMode          (routes, targets)           BotDebugPublisher on/off (renew every few seconds)
--      FunBots:BotStateMode       (seconds)                   BotState samples every that many s (0: off; renew
--                                                             within 30 s)

---@type Logger
local m_Logger = Logger("PluginManager", true)

-- seconds without a renewal before a SpawnExternally lease of another mod ends
local SPAWN_LEASE_MAX = 60.0

function PluginManager:__init()
	self:RegisterVars()
	self:RegisterRemoteEvents()
end

function PluginManager:RegisterVars()
	---@type table<string, table>
	self.m_Plugins = {}
	---@type table<string, {callback: function, priority: number}[]>
	self.m_Hooks = {}
end

-- =============================================
-- Plugin Registration
-- =============================================

---Register a plugin with a unique name
---@param p_Name string Unique identifier for the plugin
---@param p_Plugin table Plugin instance with optional lifecycle methods
function PluginManager:Register(p_Name, p_Plugin)
	if self.m_Plugins[p_Name] then
		m_Logger:Warning("Plugin '" .. p_Name .. "' is already registered, replacing...")
	end

	self.m_Plugins[p_Name] = p_Plugin
	m_Logger:Write("Plugin registered: " .. p_Name)

	-- Call OnRegister lifecycle method if it exists
	if p_Plugin.OnRegister then
		local s_Success, s_Error = pcall(function()
			p_Plugin:OnRegister()
		end)

		if not s_Success then
			m_Logger:Error("Plugin '" .. p_Name .. "' OnRegister failed: " .. tostring(s_Error))
		end
	end
end

---Unregister a plugin
---@param p_Name string Plugin name to unregister
function PluginManager:Unregister(p_Name)
	local s_Plugin = self.m_Plugins[p_Name]

	if not s_Plugin then
		m_Logger:Warning("Plugin '" .. p_Name .. "' is not registered")
		return
	end

	-- Call OnUnregister lifecycle method if it exists
	if s_Plugin.OnUnregister then
		local s_Success, s_Error = pcall(function()
			s_Plugin:OnUnregister()
		end)

		if not s_Success then
			m_Logger:Error("Plugin '" .. p_Name .. "' OnUnregister failed: " .. tostring(s_Error))
		end
	end

	self.m_Plugins[p_Name] = nil
	m_Logger:Write("Plugin unregistered: " .. p_Name)
end

---Check if a plugin is registered
---@param p_Name string Plugin name
---@return boolean
function PluginManager:HasPlugin(p_Name)
	return self.m_Plugins[p_Name] ~= nil
end

---Get a registered plugin by name
---@param p_Name string Plugin name
---@return table|nil
function PluginManager:GetPlugin(p_Name)
	return self.m_Plugins[p_Name]
end

---Get all registered plugin names
---@return string[]
function PluginManager:GetPluginNames()
	local s_Names = {}
	for l_Name, _ in pairs(self.m_Plugins) do
		s_Names[#s_Names + 1] = l_Name
	end
	return s_Names
end

-- =============================================
-- Hook System
-- =============================================

---Add a hook callback for a specific hook name
---Hooks are called in priority order (higher priority = called first)
---@param p_HookName string Name of the hook to attach to
---@param p_Callback function Callback function to invoke
---@param p_Priority? number Priority (default 0, higher = runs first)
function PluginManager:AddHook(p_HookName, p_Callback, p_Priority)
	if type(p_Callback) ~= "function" then
		m_Logger:Error("AddHook: callback must be a function")
		return
	end

	self.m_Hooks[p_HookName] = self.m_Hooks[p_HookName] or {}

	table.insert(self.m_Hooks[p_HookName], {
		callback = p_Callback,
		priority = p_Priority or 0
	})

	-- Sort by priority descending (higher priority first)
	table.sort(self.m_Hooks[p_HookName], function(a, b)
		return a.priority > b.priority
	end)
end

---Remove a specific hook callback
---@param p_HookName string Name of the hook
---@param p_Callback function The callback to remove
function PluginManager:RemoveHook(p_HookName, p_Callback)
	local s_Hooks = self.m_Hooks[p_HookName]
	if not s_Hooks then
		return
	end

	for l_Index = #s_Hooks, 1, -1 do
		if s_Hooks[l_Index].callback == p_Callback then
			table.remove(s_Hooks, l_Index)
		end
	end
end

---Call hooks until one returns a non-nil value (override pattern)
---Use this when you want plugins to be able to override default behavior
---@param p_HookName string Name of the hook
---@param ... any Arguments to pass to hook callbacks
---@return any First non-nil result from a hook callback, or nil
function PluginManager:CallHook(p_HookName, ...)
	local s_Hooks = self.m_Hooks[p_HookName]
	if not s_Hooks then
		return nil
	end

	for _, l_Hook in ipairs(s_Hooks) do
		local s_Success, s_Result = pcall(l_Hook.callback, ...)

		if not s_Success then
			m_Logger:Error("Hook '" .. p_HookName .. "' callback failed: " .. tostring(s_Result))
		elseif s_Result ~= nil then
			-- First non-nil result wins
			return s_Result
		end
	end

	return nil
end

---Call all hooks and collect non-nil results
---Use this when you want to aggregate results from multiple plugins
---@param p_HookName string Name of the hook
---@param ... any Arguments to pass to hook callbacks
---@return any[] Array of non-nil results from all hook callbacks
function PluginManager:CallHookAll(p_HookName, ...)
	local s_Hooks = self.m_Hooks[p_HookName]
	if not s_Hooks then
		return {}
	end

	local s_Results = {}

	for _, l_Hook in ipairs(s_Hooks) do
		local s_Success, s_Result = pcall(l_Hook.callback, ...)

		if not s_Success then
			m_Logger:Error("Hook '" .. p_HookName .. "' callback failed: " .. tostring(s_Result))
		elseif s_Result ~= nil then
			s_Results[#s_Results + 1] = s_Result
		end
	end

	return s_Results
end

---Call hooks that can modify a value (filter pattern)
---Each hook receives the value and can return a modified version
---@param p_HookName string Name of the hook
---@param p_Value any The initial value to filter
---@param ... any Additional arguments to pass to hook callbacks
---@return any The filtered value after all hooks have processed it
function PluginManager:FilterHook(p_HookName, p_Value, ...)
	local s_Hooks = self.m_Hooks[p_HookName]
	if not s_Hooks then
		return p_Value
	end

	local s_CurrentValue = p_Value

	for _, l_Hook in ipairs(s_Hooks) do
		local s_Success, s_Result = pcall(l_Hook.callback, s_CurrentValue, ...)

		if not s_Success then
			m_Logger:Error("Filter hook '" .. p_HookName .. "' callback failed: " .. tostring(s_Result))
		elseif s_Result ~= nil then
			s_CurrentValue = s_Result
		end
	end

	return s_CurrentValue
end

-- =============================================
-- Notification System
-- =============================================

---Notify all plugins of an event (no return values)
---Calls a method on all registered plugins if they have it
---@param p_EventName string Method name to call on plugins
---@param ... any Arguments to pass to the method
function PluginManager:Notify(p_EventName, ...)
	for l_Name, l_Plugin in pairs(self.m_Plugins) do
		if type(l_Plugin[p_EventName]) == "function" then
			local s_Success, s_Error = pcall(l_Plugin[p_EventName], l_Plugin, ...)

			if not s_Success then
				m_Logger:Error("Plugin '" .. l_Name .. "' " .. p_EventName .. " failed: " .. tostring(s_Error))
			end
		end
	end
end

-- =============================================
-- Other mods (Events, see the top of this file)
-- =============================================

function PluginManager:RegisterRemoteEvents()
	---@type table<string, number> owner -> game time its SpawnExternally lease ends
	self.m_SpawnLeases = {}

	Events:Subscribe('Extension:Loaded', self, function()
		Events:Dispatch('FunBots:Ready')
	end)
	Events:Subscribe('FunBots:SpawnExternally', self, self.OnRemoteSpawnExternally)
	Events:Subscribe('FunBots:SpawnResult', self, self.OnRemoteSpawnResult)
	Events:Subscribe('FunBots:WeaponAliases', self, function(_, p_Aliases)
		require('BotSpawner'):AddWeaponAliases(p_Aliases)
	end)
	Events:Subscribe('FunBots:VehicleSeats', self, function(_, p_Name, p_Seats)
		require('Vehicles'):SetSeats(p_Name, p_Seats)
	end)
	Events:Subscribe('FunBots:SquadSize', self, function(_, p_Bots)
		local s_Bots = math.tointeger(tonumber(p_Bots)) -- a number from another mod is a float
		if s_Bots ~= nil and s_Bots >= 1 and s_Bots ~= Registry.BOT_SPAWN.SQUAD_SIZE then
			Registry.BOT_SPAWN.SQUAD_SIZE = s_Bots
			m_Logger:Write('squads of ' .. s_Bots .. ' bots, set by another mod')
		end
	end)

	-- A lease of another mod answers the spawn hook, and its spawn requests go out as events.
	self:AddHook('BotSpawner:SpawnExternally', function()
		if self:_RemoteSpawnOwner() ~= nil then return true end
		return nil
	end, 100)
	self:Register('remote-mods', {
		OnBotSpawnRequested = function(_, p_Bot)
			if self:_RemoteSpawnOwner() == nil or p_Bot.m_Player == nil then return end
			Events:Dispatch('FunBots:SpawnRequested', p_Bot.m_Player.id, p_Bot.m_Player.teamId, p_Bot.m_Player.squadId)
		end,
	})
end

---The mod whose SpawnExternally lease holds now, or nil.
---@return string|nil
function PluginManager:_RemoteSpawnOwner()
	local s_Now = require('__shared/Utilities'):GetTime()
	for l_Owner, l_Until in pairs(self.m_SpawnLeases) do
		if s_Now < l_Until then return l_Owner end
	end
	return nil
end

---@param p_Owner string
---@param p_Seconds number
function PluginManager:OnRemoteSpawnExternally(p_Owner, p_Seconds)
	local s_Owner = tostring(p_Owner)
	local s_Seconds = math.min(math.max(tonumber(p_Seconds) or 0, 0), SPAWN_LEASE_MAX)
	local s_Had = self:_RemoteSpawnOwner() ~= nil
	if s_Seconds <= 0 then
		self.m_SpawnLeases[s_Owner] = nil
	else
		self.m_SpawnLeases[s_Owner] = require('__shared/Utilities'):GetTime() + s_Seconds
	end
	local s_Has = self:_RemoteSpawnOwner() ~= nil
	if s_Has ~= s_Had then
		m_Logger:Write(s_Has and ('bot soldiers are spawned by ' .. s_Owner) or 'bot soldiers are spawned by fun-bots again')
	end
end

---@param p_PlayerId integer
---@param p_Ok boolean
---@param p_Text string|nil
function PluginManager:OnRemoteSpawnResult(p_PlayerId, p_Ok, p_Text)
	if not p_Ok then return end -- the bot waits; its respawn timer asks again
	local s_Id = math.tointeger(tonumber(p_PlayerId) or -1) or -1
	local s_Bot = require('BotManager'):GetBotById(s_Id)
	if s_Bot == nil then return end
	local s_Ok, s_Summary = pcall(function() return require('BotSpawner'):ReadWeaponsFromSoldier(s_Bot) end)
	if not s_Ok then
		m_Logger:Warning('weapons read failed for ' .. tostring(s_Id) .. ': ' .. tostring(s_Summary))
		return
	end
	Events:Dispatch('FunBots:BotLoadout', s_Id, s_Summary)
end

-- =============================================
-- Lifecycle Events
-- =============================================

---Called when level is destroyed - notify all plugins
function PluginManager:OnLevelDestroy()
	self:Notify("OnLevelDestroy")
end

---Called when level is loaded - notify all plugins
---@param p_LevelName string
---@param p_GameMode string
function PluginManager:OnLevelLoaded(p_LevelName, p_GameMode)
	self:Notify("OnLevelLoaded", p_LevelName, p_GameMode)
end

-- =============================================
-- Singleton
-- =============================================

if g_PluginManager == nil then
	---@type PluginManager
	g_PluginManager = PluginManager()
end

return g_PluginManager
