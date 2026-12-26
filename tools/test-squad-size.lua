-- FunBots:SquadSize: another mod sets how many bots a squad gets.  tools/lua54 tools/test-squad-size.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
function class() local c = {}; c.__index = c; return setmetatable(c, { __call = function(cls, ...) local o = setmetatable({}, cls); if o.__init then o:__init(...) end; return o end }) end
Logger = function() return { Write = function() end, Warning = function() end, Error = function() end } end
local subs = {}
Events = { Dispatch = function() end, Subscribe = function(_, name, obj, fn) subs[name] = function(...) return (fn or obj)(obj, ...) end end }
Hooks = { Install = function() end }
Registry = { BOT_SPAWN = { SQUAD_SIZE = 4 } }
setmetatable(_G, { __index = function(_, k) return k ~= 'g_PluginManager' and setmetatable({}, { __index = function() return function() end end }) or nil end })
dofile(HERE .. '/ext/Server/PluginManager.lua')
assert(type(subs['FunBots:SquadSize']) == 'function', 'listens')
subs['FunBots:SquadSize'](7.0)
assert(Registry.BOT_SPAWN.SQUAD_SIZE == 7 and math.type(Registry.BOT_SPAWN.SQUAD_SIZE) == 'integer', 'a float from another mod')
for _, bad in ipairs({ 0, -1, 2.5, 'x' }) do subs['FunBots:SquadSize'](bad) end
subs['FunBots:SquadSize'](nil)
assert(Registry.BOT_SPAWN.SQUAD_SIZE == 7, 'nonsense changes nothing')
print('PASS: squad size set by another mod')
