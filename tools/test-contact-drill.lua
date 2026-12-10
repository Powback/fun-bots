-- Deterministic test for the contact drill's manoeuvre element: a member far from the leader (respawned at a main)
-- takes no role and moves to the leader; against an enemy beyond FLANK_RANGE the pair bounds cover to cover toward
-- it, and once in range it flanks; the report counts the bounds.
--   tools/lua54 tools/test-contact-drill.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
function class(p_Name)
	local c = {}
	c.__index = c
	return setmetatable(c, { __call = function(cls, ...) local o = setmetatable({}, cls); if o.__init then o:__init(...) end; return o end })
end
local logged = {}
Logger = function() return { Write = function(_, l) logged[#logged + 1] = l end, Warning = function() end, Error = function() end } end
Events = { Subscribe = function() end, Dispatch = function() end }
NetEvents = Events
UpdatePass = { UpdatePass_PostFrame = 1 }
BotMoveSpeeds = { Sprint = 4, Normal = 3, SlowCrouch = 1 }
VehicleTypes, VehicleTerrains, VehicleData = { LightVehicle = 1 }, { Land = 1 }, {}
VehicleIconType = { Tank = 14, IFV = 7 }
TeamId = { Team1 = 1, Team2 = 2 }
WeaponTypes = { Rocket = 9, MissileLand = 10, Assault = 1 }
RayCastFlags = { DontCheckWater = 1, DontCheckCharacter = 2, DontCheckRagdoll = 4 }
MathUtils = { GetRandomInt = function() return 1 end }
local function V(x, y, z)
	return { x = x, y = y, z = z,
		Distance = function(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2) end,
		Clone = function(a) return V(a.x, a.y, a.z) end }
end
Vec3 = V
RaycastManager = { CollisionRaycast = function() return {} end }
local enemy = { id = 99, teamId = 2, soldier = { worldTransform = { trans = V(80, 0, 0) } } }
local bots = {}
local function bot(id, x)
	local b = { m_Player = { id = id, name = 'b' .. id, teamId = 1, squadId = 1, soldier = { worldTransform = { trans = V(x, 0, 0) } } },
		_FollowWayPoints = {}, _ShootPlayer = enemy }
	b.IsInactive = function() return false end
	b.ShootAt = function() return true end
	b.AbortAttack = function() end
	bots[#bots + 1] = b
	return b
end
local function move(b, x) b.m_Player.soldier.worldTransform.trans = V(x, 0, 0) end
local leader, lead, second, rifle, straggler = bot(1, 0), bot(2, 2), bot(3, 3), bot(4, 1), bot(5, -200)
package.preload['BotManager'] = function() return { GetBots = function() return bots end, GetBotById = function() end,
	SetupBotFollowing = function(_, b, p) b._FollowTargetPlayer = p end } end
package.preload['BotSpawner'] = function() return {} end
package.preload['__shared/Utilities'] = function() return { GetTime = function() return 0 end } end
package.preload['PluginManager'] = function() return { AddHook = function() end, Register = function() end } end
package.preload['Vehicles'] = function() return {} end
-- the walk mesh: a point every 2 m along x from -220 to 120; cover (high, facing +x) at x 24 and x 46
local mesh = { Points = {} }
for x = -220, 120, 2 do
	local cover = (x == 24 or x == 46) and 1 or 0
	mesh.Points[#mesh.Points + 1] = { Position = V(x, 0, 0), X = x, Z = 0, Cover = cover, CoverLow = 0, CoverHigh = cover }
end
-- a row beside the enemy (z 18), where the flank point lies
for x = 60, 100, 2 do mesh.Points[#mesh.Points + 1] = { Position = V(x, 0, 18), X = x, Z = 18, Cover = 0, CoverLow = 0, CoverHigh = 0 } end
package.preload['NavZones'] = function() return {
	GetMesh = function() return mesh end,
	PointsAround = function(_, m, pos, range) local r = {} for i, p in ipairs(m.Points) do if p.Position:Distance(pos) <= range then r[#r + 1] = i end end return r end,
	Closest = function(_, m, pos) local best, bd for i, p in ipairs(m.Points) do local d = p.Position:Distance(pos) if bd == nil or d < bd then best, bd = i, d end end return best end,
	CoveredFrom = function(_, p, threat, standing) return threat.x > p.X and (p.CoverHigh or 0) > 0 end,
} end
local walked = {}
g_CommanderExecutor = { RouteBot = function(_, b, t) return { { Position = t } } end,
	CommandBot = function(_, b, tag, pts) walked[#walked + 1] = { bot = b, tag = tag, at = pts[1] and pts[1].Position } end }
g_SquadLeaderAI, g_CommanderAI = {}, { Kits = function() return {} end }
dofile(HERE .. '/ext/Server/SquadLeaderAI.lua')
local ai = setmetatable({ m_Squads = {} }, SquadLeaderAI)
local state = { Team = 1, Squad = 1, Following = {} }
local function last(b, tag)
	for i = #walked, 1, -1 do if walked[i].bot == b and (tag == nil or walked[i].tag == tag) then return walked[i] end end
end

-- contact: the straggler 200 m back goes to the leader and gets no role; the lead is 78 m out, so it bounds to the
-- cover at x 24, not to a flank point beside the enemy
assert(ai:_Contact(state, leader, bots, 0), 'the drill owns the squad')
assert(last(straggler, 'catchup') and last(straggler, 'catchup').at.x == 0, 'the straggler moves to the leader')
assert(last(straggler, 'flank') == nil and last(straggler, 'cover') == nil, 'the straggler has no role')
local w = last(lead)
assert(w and w.tag == 'moveup' and w.at.x == 24, 'first bound to the cover at x 24, got ' .. tostring(w and w.tag) .. ' ' .. tostring(w and w.at.x))
assert(state.Contact.Flank.Stage == 'bound')
-- bound reached: the next one, to the cover at x 46 (34 m from the enemy: in flank range from there)
move(lead, 24)
ai:_Contact(state, leader, bots, 5)
w = last(lead)
assert(w.tag == 'moveup' and w.at.x == 46, 'second bound to x 46, got ' .. w.tag .. ' ' .. w.at.x)
assert(state.Contact.Flank.Progressing, 'a reached bound counts as progress')
-- second bound reached, in range: no more bounds, the flank follows
move(lead, 46)
ai:_Contact(state, leader, bots, 10)
ai:_Contact(state, leader, bots, 11)
w = last(lead)
assert(w.tag == 'flank' and state.Contact.Flank.Stage == 'flank', 'in range: flank, got ' .. w.tag)
assert(w.at.x == 80 and w.at.z == 18, 'the flank point is beside the enemy')
-- the report carries the bounds
enemy.soldier = nil
for _, b in ipairs(bots) do b._ShootPlayer = nil end
ai:_Contact(state, leader, bots, 30)
local report
for _, l in ipairs(logged) do if l:find('CONTACT REPORT') then report = l end end
assert(report and report:find('bounds 2'), tostring(report))

-- fall back: a new contact with five, three of them die and two enemies are still up: everyone goes to cover
-- about 30 m away from the enemy, and once there the contact ends as 'fellback'
enemy.soldier = { worldTransform = { trans = V(80, 0, 0) } }
local enemy2 = { id = 98, teamId = 2, soldier = { worldTransform = { trans = V(82, 0, 0) } } }
for _, b in ipairs(bots) do move(b, 10) end
move(straggler, 12)
state.Contact, state.ContactCooldown = nil, nil
for _, b in ipairs(bots) do b._ShootPlayer = enemy end
ai:_Contact(state, leader, bots, 100)
assert(state.Contact and state.Contact.Report.Start == 5, 'a contact of five')
local alive = { leader, lead }
lead._ShootPlayer = enemy2
ai:_Contact(state, leader, alive, 101)
assert(state.Contact.FallBack ~= nil, 'two of five left against two: fall back')
local fb = last(leader)
assert(fb.tag == 'cover' and fb.at.x < 10, 'back, away from the enemy: ' .. fb.tag .. ' ' .. fb.at.x)
assert(last(lead).tag == 'cover' and last(lead).at.x < 10)
move(leader, last(leader).at.x); move(lead, last(lead).at.x)
ai:_Contact(state, leader, alive, 103)
assert(state.Contact.FallBack.Done, 'everyone back')
ai:_Contact(state, leader, alive, 104)
for _, l in ipairs(logged) do if l:find('CONTACT REPORT') then report = l end end
assert(state.Contact == nil and report:find('outcome fellback'), tostring(report))
-- an engaging, unsuppressed base-of-fire member keeps fighting where it stands; once suppressed it goes to cover
state.Contact, state.ContactCooldown = nil, nil
enemy.soldier = { worldTransform = { trans = V(80, 0, 0) } }
for _, b in ipairs(bots) do move(b, 10); b._ShootPlayer = enemy; b.m_Suppression = 0 end
local before = #walked
ai:_Contact(state, leader, bots, 200)
for i = before + 1, #walked do assert(not (walked[i].bot == leader and walked[i].tag == 'cover'), 'engaging leader keeps its position') end
assert(state.Contact.Cover[leader.m_Player.id].Fighting, 'marked as fighting from position')
leader.m_Suppression = 0.6
ai:_Contact(state, leader, bots, 201)
assert(last(leader).tag == 'cover', 'suppressed: to cover, got ' .. tostring(last(leader).tag))
print('PASS: straggler rejoins without a role, the pair bounds cover to cover out of flank range, then flanks; report counts bounds; a beaten squad falls back to cover and ends the contact; a winning soldier fights from position until suppressed')
