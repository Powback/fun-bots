-- Bot:IsMateInFire: a teammate in the line of fire holds it, nobody else does.  tools/lua54 tools/test-mate-in-fire.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
local now = 0
Logger = function() return { Write = function() end } end
for _, name in ipairs({ 'Vehicles', 'ServerRaycasts' }) do package.loaded[name] = {} end
package.loaded['__shared/Utilities'] = { GetTime = function() return now end }
WeaponTypes = { Assault = 3, Rocket = 8, MissileAir = 18, MissileLand = 19, NadeLauncher = 21 }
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
assert(not check(at(1, 0, 0.6), { 3, 0, 0 }), 'shoulder to shoulder in a room')
assert(check(at(10, 0, 0.7), { 50, 0, 0 }), 'the line is wider farther out')
assert(not check(at(-2, 0, 0), { 50, 0, 0 }), 'behind')
assert(not check(at(12, 0, 0), { 10, 0, 0 }), 'behind the enemy')
assert(not check(at(40, 0, 0), { 80, 0, 0 }), 'far ahead')
assert(not check(at(10, 5, 0), { 50, 0, 0 }), 'on the floor above')
assert(check(at(10, 5, 0), { 20, 10, 0 }), 'on the slope the shot goes up')
assert(not check(at(5, 0, 0), { 50, 0, 0 }, 3), 'out of the given range')
-- still turning: the gun points along +z (yaw 0) while the target is along +x
bot.m_Input = { authoritativeAimingYaw = 0.0 }
assert(check(at(0.2, 0, 4), { 50, 0, 0 }), 'in front of the gun of a bot that still turns')
assert(not check(at(3, 0, 4), { 50, 0, 0 }), 'between the gun and the target line')
bot.m_Input = nil
-- a rocket: nobody near the target, and the target not at one's feet
bot.m_ActiveWeapon = { type = WeaponTypes.Rocket }
assert(check(at(48, 0, 5), { 50, 0, 0 }), 'a mate next to the target of a rocket')
assert(not check(at(30, 0, 9), { 50, 0, 0 }), 'nobody near it')
assert(check(at(2, 0, 0.9), { 50, 0, 0 }), 'at the shoulder of the man in front')
assert(check(at(-30, 0, 9), { 9, 0, 0 }), 'a rocket at 9 m')
bot.m_ActiveWeapon = { type = WeaponTypes.Assault }
assert(not check(at(48, 0, 5), { 50, 0, 0 }), 'a rifle there')
mates = { me, at(2, 0, 0) }
assert(not bot:IsMateInFire({ x = 50, y = 0, z = 0 }), 'one answer holds for a moment')
print('PASS: teammates in the line of fire')
