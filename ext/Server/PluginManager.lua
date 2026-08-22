---@class PluginManager
---@overload fun():PluginManager
PluginManager = class('PluginManager')

---@type Logger
local m_Logger = Logger("PluginManager", true)

function PluginManager:__init()
	self:RegisterVars()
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
