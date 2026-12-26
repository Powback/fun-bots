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
local function at(x, y, z, vx, vz) return { soldier = { velocity = { x = vx or 0, y = 0, z = vz or 0 }, worldTransform = { trans = { x = x, y = y, z = z } } } } end
local mates = {}
local enemies = {}
PlayerManager = { GetPlayersByTeam = function() return mates end, GetPlayers = function() return enemies end }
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
assert(not check(at(12, 0, 0), { 9, 0, 0 }), 'behind an enemy at arm\'s length')
assert(check(at(16, 0, 0.3), { 14, 0, 0 }), 'two metres behind the enemy: a miss hits him')
assert(not check(at(30, 0, 0), { 14, 0, 0 }), 'far behind the enemy')
assert(check(at(58, 0, 0.9), { 65, 0, 0 }) and check(at(90, 0, 0.2), { 91, 0, 0 }), 'far ahead')
assert(not check(at(58, 0, 1.2), { 65, 0, 0 }), 'far ahead, beside the lane')
assert(check(at(4, 0, 1.2, 0, -5), { 50, 0, 0 }), 'about to run into the line')
assert(not check(at(4, 0, 1.2, 0, 5), { 50, 0, 0 }) and not check(at(4, 0, 1.2, 5, 0), { 50, 0, 0 }), 'runs away from it, or along it')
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
assert(check(at(50, 0, 6), { 39, 0, 0 }), 'where a rocket that misses goes off')
assert(not check(at(75, 0, 6), { 39, 0, 0 }), 'far behind its target')
assert(check(at(2, 0, 0.9), { 50, 0, 0 }), 'at the shoulder of the man in front')
assert(check(at(-30, 0, 9), { 9, 0, 0 }), 'a rocket at 9 m')
-- an enemy right in front of a rocket meant for something behind him
me.teamId = 1
local function enemy(x, z) local s_Enemy = at(x, 0, z); s_Enemy.teamId = 2; enemies = { me, s_Enemy } end
enemy(3, 0.3)
assert(check(at(-30, 0, 9), { 50, 0, 0 }), 'an enemy at the muzzle')
enemy(3, 4)
assert(not check(at(-30, 0, 9), { 50, 0, 0 }), 'an enemy beside the line')
enemy(20, 0)
assert(not check(at(-30, 0, 9), { 50, 0, 0 }), 'an enemy 20 m away')
enemy(3, 0.3)
bot.m_ActiveWeapon = { type = WeaponTypes.Assault }
assert(not check(at(-30, 0, 9), { 50, 0, 0 }), 'a rifle does not mind him')
enemies, bot.m_ActiveWeapon = {}, { type = WeaponTypes.Rocket }
-- something in front of the launcher, though the target is in sight; a rifle does not mind
Vec3 = function(x, y, z) return { x = x, y = y, z = z } end
RayCastFlags = { DontCheckWater = 1, DontCheckCharacter = 2, DontCheckRagdoll = 4 }
local wall = 3.0 -- a wall at x = 3, up to 1.3 m high
RaycastManager = { CollisionRaycast = function(_, a, b) return a.x < wall and b.x > wall and a.y < 1.3 and { { position = b } } or {} end }
assert(check(at(-30, 0, 9), { 50, 0, 0 }), 'a rocket over a sill')
wall = 20.0
assert(not check(at(-30, 0, 9), { 50, 0, 0 }), 'a wall 20 m away')
wall = 3.0
bot.m_ActiveWeapon = { type = WeaponTypes.Assault }
assert(not check(at(-30, 0, 9), { 50, 0, 0 }), 'a rifle over a sill')
assert(not check(at(48, 0, 5), { 50, 0, 0 }), 'a rifle there')
mates = { me, at(2, 0, 0) }
assert(not bot:IsMateInFire({ x = 50, y = 0, z = 0 }), 'one answer holds for a moment')
print('PASS: teammates in the line of fire')
