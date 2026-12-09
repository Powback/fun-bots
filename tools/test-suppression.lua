-- Deterministic test for Suppression.lua: fire from enemy bots builds suppression, a hit adds a step, it decays
-- (faster once the fire stops), a bot held above 0.8 for 3 s is pinned; teammates and far shooters do not count.
--   tools/lua54 tools/test-suppression.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
function class(p_Name)
	local c = {}
	c.__index = c
	return setmetatable(c, { __call = function(cls, ...) local o = setmetatable({}, cls); if o.__init then o:__init(...) end; return o end })
end
Logger = function() return { Write = function() end, Warning = function() end, Error = function(_, l) error(l) end } end
Events = { Subscribe = function() end, Dispatch = function() end }
local function V(x, y, z)
	return { x = x, y = y, z = z, Distance = function(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2) end }
end
local function player(id, team, x)
	return { id = id, teamId = team, soldier = { worldTransform = { trans = V(x, 0, 0) } } }
end
local target = { m_Player = player(1, 1, 0) }
local shooterA = { m_Player = player(2, 2, 50) }
local shooterB = { m_Player = player(3, 2, 60) }
local mate = { m_Player = player(4, 1, 10) }
local far = { m_Player = player(5, 2, 500) }
local bots = { target, shooterA, shooterB, mate, far }
package.preload['BotManager'] = function() return { GetBots = function() return bots end } end
local sup = dofile(HERE .. '/ext/Server/Suppression.lua')
local function run(seconds) for _ = 1, math.floor(seconds / 0.25) do sup:Step(bots, 0.25) end end
local function near(a, b) return math.abs(a - b) < 1e-6 end

-- a teammate and a shooter 500 m away do not suppress
mate._ShootPlayer = target.m_Player
far._ShootPlayer = target.m_Player
run(2)
assert(target.m_Suppression == 0, 'teammate and far shooter ignored: ' .. target.m_Suppression)
mate._ShootPlayer, far._ShootPlayer = nil, nil
-- two enemy bots firing: +0.24/s - 0.1/s = 0.14/s
shooterA._ShootPlayer, shooterB._ShootPlayer = target.m_Player, target.m_Player
run(2)
assert(near(target.m_Suppression, 0.28), 'two shooters for 2 s: ' .. target.m_Suppression)
assert(not target.m_Pinned)
-- a hit adds 0.4
sup:OnHit(target)
assert(near(target.m_Suppression, 0.68), 'hit: ' .. target.m_Suppression)
-- held above 0.8 for 3 s: pinned
run(2)
assert(target.m_Suppression >= 0.8 and not target.m_Pinned, 'above 0.8, not yet pinned')
run(3)
assert(target.m_Pinned, 'pinned after 3 s above 0.8')
-- fire stops: 0.1/s for 2 s, then 0.2/s; pinned ends at once below 0.8
shooterA._ShootPlayer, shooterB._ShootPlayer = nil, nil
local before = target.m_Suppression
run(2)
assert(near(target.m_Suppression, before - 0.2), 'first 2 s quiet: slow decay ' .. target.m_Suppression)
run(1)
assert(near(target.m_Suppression, before - 0.4), 'then twice as fast ' .. target.m_Suppression)
assert(not target.m_Pinned, 'no longer pinned')
-- a dead bot resets
target.m_Player.soldier = nil
run(0.25)
assert(target.m_Suppression == 0 and not target.m_Pinned, 'dead: reset')
print('PASS: suppression builds from enemy bot fire and hits, ignores teammates and far shooters, pins after 3 s, decays faster when quiet')
