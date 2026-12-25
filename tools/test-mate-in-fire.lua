-- Bot:IsMateInFire: a teammate in the line of fire holds it, nobody else does.  tools/lua54 tools/test-mate-in-fire.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
local now = 0
Logger = function() return { Write = function() end } end
for _, name in ipairs({ 'Vehicles', 'ServerRaycasts' }) do package.loaded[name] = {} end
package.loaded['__shared/Utilities'] = { GetTime = function() return now end }
Bot = {}
Bot.__index = Bot
setmetatable(_G, { __index = function() return setmetatable({}, { __index = function() return 0 end }) end })
dofile(HERE .. '/ext/Server/Bot/BotAttacking.lua')
local function at(x, y, z) return { soldier = { worldTransform = { trans = { x = x, y = y, z = z } } } } end
local mates = {}
PlayerManager = { GetPlayersByTeam = function() return mates end }
local me = at(0, 0, 0)
local bot = setmetatable({ m_Player = me }, Bot)
local function check(mate, target, range)
	mates = { me, mate }
	now = now + 1
	return bot:IsMateInFire({ x = target[1], y = target[2], z = target[3] }, range)
end
assert(check(at(2, 0, 0.3), { 50, 0, 0 }), 'two metres ahead in the line')
assert(not check(at(2, 0, 1.5), { 50, 0, 0 }), 'beside the line')
assert(not check(at(-2, 0, 0), { 50, 0, 0 }), 'behind')
assert(not check(at(12, 0, 0), { 10, 0, 0 }), 'behind the enemy')
assert(not check(at(40, 0, 0), { 80, 0, 0 }), 'far ahead')
assert(not check(at(10, 5, 0), { 50, 0, 0 }), 'on the floor above')
assert(check(at(10, 5, 0), { 20, 10, 0 }), 'on the slope the shot goes up')
assert(not check(at(5, 0, 0), { 50, 0, 0 }, 3), 'out of the given range')
mates = { me, at(2, 0, 0) }
assert(not bot:IsMateInFire({ x = 50, y = 0, z = 0 }), 'one answer holds for a moment')
print('PASS: teammates in the line of fire')
