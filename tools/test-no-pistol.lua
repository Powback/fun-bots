-- A bot whose kit has no pistol (another mod's kit) reloads its empty rifle. Its pistol slot can hold an ammo bag.
--   tools/lua54 tools/test-no-pistol.lua
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
local function names() return setmetatable({}, { __index = function(_, k) return k end }) end
BotWeapons, BotActionFlags, EntryInputActionEnum, WeaponTypes = names(), names(), names(), names()
WeaponSlot = {}
for i = 0, 8 do WeaponSlot['WeaponSlot_' .. i] = i end
Config, Bot = { BotWeapon = BotWeapons.Auto }, {}
dofile(HERE .. '/ext/Server/Bot/BotWeaponHandling.lua')

-- the inputs one update gives for a bot that wants its pistol
local function inputs(pistol, pistolSlot, currentSlot, rounds, reloading)
	local pressed = {}
	local weapons = {}
	for i = 1, 8 do weapons[i] = { primaryAmmo = i == 1 and rounds or 1, secondaryAmmo = 0 } end
	local bot = setmetatable({
		_WeaponToUse = BotWeapons.Pistol, m_Primary = 'rifle', m_ActiveWeapon = 'rifle', m_Pistol = pistol, m_PistolSlot = pistolSlot,
		_RocketCooldownTimer = -1, _DistanceToPlayer = 10, GetFirstShotDelay = function() return 0 end,
		_SetInput = function(_, input, value) pressed[input] = value end,
		m_Player = { soldier = { isReloading = reloading, weaponsComponent = { currentWeaponSlot = currentSlot, weapons = weapons } } }
	}, { __index = Bot })
	bot:UpdateWeaponSelection(0.1)
	return pressed, bot, weapons
end

local p, bot, weapons = inputs(nil, nil, 0, 0, false)
assert(p.EIAReload == 1 and p.EIASelectWeapon2 == nil and bot._WeaponToUse == BotWeapons.Primary, 'no pistol: reloads the rifle')
assert(weapons[2].secondaryAmmo == 0, 'the ammo bag is not filled up')
assert(inputs(nil, nil, 0, 0, true).EIAReload == nil, 'not again while it reloads')
assert(inputs(nil, nil, 0, 5, false).EIAReload == nil, 'nor with rounds left')
assert(inputs(nil, nil, 1, 0, false).EIASelectWeapon1 == 1, 'puts the ammo bag away')
assert(inputs('pistol', nil, 0, 0, false).EIASelectWeapon2 == 1, 'own kits: the pistol as before')
assert(inputs('pistol', 3, 0, 0, false).EIASelectWeapon4 == 1, 'a pistol in another slot')
-- the server setting "pistols only": without a pistol the rifle, not whatever is in the pistol's place
Config.BotWeapon = BotWeapons.Pistol
p, bot = inputs(nil, nil, 0, 5, false)
assert(p.EIASelectWeapon2 == nil and bot.m_ActiveWeapon == 'rifle', 'pistols only, no pistol: keeps the rifle')
assert(inputs(nil, nil, 1, 5, false).EIASelectWeapon1 == 1, 'and takes it out')
assert(inputs(nil, nil, 0, 0, false).EIAReload == 1, 'and reloads it')
assert(inputs('pistol', nil, 0, 5, false).EIASelectWeapon2 == 1, 'pistols only, with a pistol')
print('PASS: no pistol, no ammo bags')
