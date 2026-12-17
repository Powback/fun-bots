-- Deterministic tests for Weapon.unlockPathsOf / Weapon.fromSoldierWeapon: the unlock-asset path(s) a soldier
-- weapon's blueprint name resolves to, for stock weapons, also the ones other mods' kits hand out by blueprint. Run with a Lua 5.4
-- runner (vu-devenv tools/lua54):
--   tools/lua54 tools/test-weapon-paths.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'

-- VEXT environment stubs: enough to load the module without the engine
function class(p_Name)
	local c = {}
	c.__index = c
	return setmetatable(c, { __call = function(cls, ...) local o = setmetatable({}, cls); if o.__init then o:__init(...) end; return o end })
end
Logger = function() return { Write = function() end, Warning = function() end, Error = function() end } end
Debug = { Shared = { MODIFICATIONS = false } }
dofile(HERE .. '/ext/Shared/Constants/WeaponTypes.lua')
local Weapon = dofile(HERE .. '/ext/Shared/WeaponClass.lua')

-- the unlock assets fun-bots' own weapon list names: the stock asset names, as the engine has them
local KNOWN = {}
do
	local f = assert(io.open(HERE .. '/ext/Shared/WeaponList.lua'))
	local text = f:read('a')
	f:close()
	for path in text:gmatch("'(Weapons/[^'/]+/U_[^'/]+)'") do KNOWN[path] = true end
	assert(KNOWN['Weapons/AK74M/U_AK74M'] and KNOWN['Weapons/M4A1/U_M4A1'] and KNOWN['Weapons/XP1_MG36/U_MG36'], 'weapon list parsed')
end

local function list(t) return table.concat(t, ', ') end
local function firstKnown(name)
	for _, p in ipairs(Weapon.unlockPathsOf(name)) do if KNOWN[p] then return p end end
	return nil
end

-- stock: the unlock asset is U_<leaf>, tried first
local paths, leaf = Weapon.unlockPathsOf('Weapons/M4A1/M4A1')
assert(leaf == 'M4A1' and paths[1] == 'Weapons/M4A1/U_M4A1', list(paths))
assert(firstKnown('Weapons/M4A1/M4A1') == 'Weapons/M4A1/U_M4A1')
assert(firstKnown('Weapons/RPG7/RPG7') == nil and Weapon.unlockPathsOf('Weapons/RPG7/RPG7')[1] == 'Weapons/RPG7/U_RPG7', 'RPG7 is listed without a path; its default is U_RPG7')

-- The AK-74 a mod's kit hands out: blueprint Weapons/AK74M/AK74, unlock asset U_AK74M (the folder's name, not the leaf). This is
-- the "badly formatted GUID string" of attempt16: U_AK74 does not exist, so the lookup fell through to Guid(path).
paths, leaf = Weapon.unlockPathsOf('Weapons/AK74M/AK74')
assert(leaf == 'AK74', leaf)
assert(paths[1] == 'Weapons/AK74M/U_AK74' and paths[2] == 'Weapons/AK74M/U_AK74M' and #paths == 2, list(paths))
assert(not KNOWN[paths[1]] and firstKnown('Weapons/AK74M/AK74') == 'Weapons/AK74M/U_AK74M')

-- an expansion folder: XP1_MG36/MG36 -> U_MG36 once (the folder without its XP prefix is the leaf: no duplicate)
paths = Weapon.unlockPathsOf('Weapons/XP1_MG36/MG36')
assert(#paths == 1 and paths[1] == 'Weapons/XP1_MG36/U_MG36', list(paths))
assert(firstKnown('Weapons/XP1_PP-19/PP-19') == 'Weapons/XP1_PP-19/U_PP-19')
assert(firstKnown('Weapons/XP2_SCAR-L/SCAR-L') == 'Weapons/XP2_SCAR-L/U_SCAR-L')

-- folder-named assets and the aliases
assert(firstKnown('Weapons/MK11/Mk11') == 'Weapons/MK11/U_MK11')
assert(firstKnown('Weapons/Remington870/Remington870MCS') == 'Weapons/Remington870/U_870')
assert(firstKnown('Weapons/Model98B/Model_98B') == 'Weapons/Model98B/U_M98B')
assert(firstKnown('Weapons/SAIGA20K/Saiga_20K') == 'Weapons/SAIGA20K/U_SAIGA_20K')
assert(firstKnown('Weapons/RPK/RPK') == 'Weapons/RPK/U_RPK-74M')
assert(firstKnown('Weapons/FIM92A/FIM92A') == 'Weapons/FIM92A/U_FIM92')

-- an unlock name given instead of the blueprint resolves to itself; degenerate input gives nothing
assert(Weapon.unlockPathsOf('Weapons/AK74M/U_AK74M')[1] == 'Weapons/AK74M/U_AK74M')
assert(#Weapon.unlockPathsOf(nil) == 0 and #Weapon.unlockPathsOf('') == 0)
assert(Weapon.unlockPathsOf('AK74M')[1] == 'Weapons/AK74M/U_AK74M', 'a bare name is a stock weapon folder')

-- every stock primary blueprint a mod's kits can hand out (a realism mod's list) whose folder fun-bots knows resolves
local KIT_BLUEPRINTS = {
	'Weapons/AK74M/AK74', 'Weapons/PP2000/PP2000', 'Weapons/AKS74u/AKS74u', 'Weapons/M1014/M1014',
	'Weapons/Remington870/Remington870MCS', 'Weapons/M16A4/M16A4', 'Weapons/M249/M249', 'Weapons/M240/M240',
	'Weapons/M4A1/M4A1', 'Weapons/MP7/MP7', 'Weapons/M9/M9', 'Weapons/MK11/Mk11', 'Weapons/MP443/MP443',
	'Weapons/Pecheneg/Pecheneg', 'Weapons/RPK/RPK', 'Weapons/SAIGA20K/Saiga_20K', 'Weapons/SVD/SVD',
	'Weapons/FIM92A/FIM92A', 'Weapons/FGM148/FGM148', 'Weapons/A91/A91', 'Weapons/AEK971/AEK971', 'Weapons/G3A3/G3A3',
	'Weapons/AN94/AN94', 'Weapons/XP1_PP-19/PP-19', 'Weapons/SKS/SKS', 'Weapons/M40A5/M40A5', 'Weapons/SV98/SV98',
	'Weapons/ASVal/ASVal', 'Weapons/M27IAR/M27IAR', 'Weapons/KH2002/KH2002', 'Weapons/XP1_MG36/MG36',
	'Weapons/XP1_HK53/HK53', 'Weapons/XP2_HK417/HK417', 'Weapons/SCAR-H/SCAR-H', 'Weapons/Glock18/Glock18',
	'Weapons/M416/M416', 'Weapons/XP1_FAMAS/FAMAS', 'Weapons/XP2_MP5K/MP5K', 'Weapons/XP2_SteyrAug/SteyrAug',
	'Weapons/XP2_JNG90/JNG90', 'Weapons/G36C/G36C', 'Weapons/XP2_MTAR/MTAR', 'Weapons/Model98B/Model_98B',
	'Weapons/XP2_LSAT/LSAT', 'Weapons/M60/M60', 'Weapons/XP1_L96/L96', 'Weapons/XP1_L85A2/L85A2', 'Weapons/XP2_L86/L86',
	'Weapons/XP2_ACR/ACR', 'Weapons/XP2_SCAR-L/SCAR-L', 'Weapons/M39EBR/M39EBR',
}
local checked, skipped = 0, {}
for _, name in ipairs(KIT_BLUEPRINTS) do
	local folder = name:match('^(Weapons/[^/]+)/')
	local folderKnown = false
	for p in pairs(KNOWN) do if p:sub(1, #folder + 1) == folder .. '/' then folderKnown = true break end end
	if folderKnown then
		assert(firstKnown(name), name .. ' resolves to none of: ' .. list(Weapon.unlockPathsOf(name)))
		checked = checked + 1
	else
		skipped[#skipped + 1] = name
	end
end
assert(checked >= 40, 'checked ' .. checked)

-- fromSoldierWeapon: the first existing candidate becomes the weapon, learned, named after the blueprint
local learned = {}
Weapon.learnStatsValues = function(self) learned[#learned + 1] = self.fullResource end
local exists = function(p) return KNOWN[p] == true end
local w, path = Weapon.fromSoldierWeapon('Weapons/AK74M/AK74', WeaponTypes.None, exists)
assert(w and w.name == 'AK74' and w.type == WeaponTypes.None and w.fullResource == 'Weapons/AK74M/U_AK74M', tostring(path))
assert(path == 'Weapons/AK74M/U_AK74M' and learned[1] == path and w:getResourcePath() == path)
w, path = Weapon.fromSoldierWeapon('Weapons/M4A1/M4A1', WeaponTypes.Assault, exists)
assert(w and w.name == 'M4A1' and w.type == WeaponTypes.Assault and path == 'Weapons/M4A1/U_M4A1')
-- nothing exists: no weapon, no learn call, the reason names every candidate
local n = #learned
w, path = Weapon.fromSoldierWeapon('Weapons/Nope/Nope', WeaponTypes.None, exists)
assert(w == nil and #learned == n and path:find('Weapons/Nope/U_Nope', 1, true), tostring(path))

print(('test-weapon-paths: ok (%d kit blueprints resolve%s)'):format(checked,
	#skipped > 0 and ', skipped (folder not in the weapon list): ' .. list(skipped) or ''))
