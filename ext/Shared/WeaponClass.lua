---@class Weapon
---@overload fun(p_Name: string, p_Extension?: string, p_Unlocks: string[], p_Type: WeaponTypes, p_FullResource?: string):Weapon
Weapon = class('Weapon')

---@type Logger
local m_Logger = Logger("Weapon", Debug.Shared.MODIFICATIONS)

---@param p_Name string
---@param p_Extension string|'"XP1"'|'"XP2"'|nil
---@param p_Unlocks string[] @length 3 or 0
---@param p_Type WeaponTypes
---@param p_FullResource string|nil
function Weapon:__init(p_Name, p_Extension, p_Unlocks, p_Type, p_FullResource)
	self.name = p_Name
	self.extension = p_Extension
	self.unlocks = p_Unlocks
	self.type = p_Type
	self.fullResource = p_FullResource

	self.damage = 0.0
	self.endDamage = 0.0
	self.damageFalloffStartDistance = 0.0
	self.damageFalloffEndDistance = 0.0
	self.bulletSpeed = 0.0
	self.bulletDrop = 0.0
	self.fireCycle = 0.0
	self.pauseCycle = 0.0
	self.reload = 0
	self.delayed = false
	self.needvalues = true
end

function Weapon:learnStatsValues()
	local s_Success = false
	---@type SoldierWeaponBlueprint
	local s_Blueprint = nil
	---@type FiringFunctionData
	local s_FireData = nil
	---@type AIWeaponData
	local s_AiData = nil
	---@type BulletEntityData
	local s_BulletData = nil

	s_Blueprint, s_Success = g_EbxEditUtils:GetWritableInstance(self:getResourcePath())

	if not s_Success then
		m_Logger:Warning('No blueprint for: ' .. self.name)
		return
	end

	s_FireData, s_Success = g_EbxEditUtils:GetWritableContainer(s_Blueprint, 'Weapon.Object.WeaponFiring.PrimaryFire')

	if not s_Success then
		m_Logger:Warning('No fireData for: ' .. self.name)
		return
	end

	s_AiData, s_Success = g_EbxEditUtils:GetWritableContainer(s_Blueprint, 'Weapon.Object.aiData')

	if not s_Success then
		m_Logger:Warning('No aiData for: ' .. self.name)
		return
	end

	-- Stats depending on weapon-type.
	local s_AiDataString = tostring(s_AiData.name)
	local s_FireDuration = 0.0
	local s_FirePause = 0.0
	local s_DelayedShot = false
	m_Logger:Write(self.name)

	if string.find(s_AiDataString, "_lmg_") ~= nil then
		m_Logger:Write("LMG")
		s_FireDuration = 1.5
		s_FirePause = 0.3
		s_DelayedShot = true
		if self.type == WeaponTypes.None then
			self.type = WeaponTypes.LMG
		end
	elseif string.find(s_AiDataString, "_sni_") ~= nil then
		m_Logger:Write("sniper")
		s_FireDuration = 0.2
		s_FirePause = 0.3
		s_DelayedShot = true
		if self.type == WeaponTypes.None then
			self.type = WeaponTypes.Sniper
		end
	elseif string.find(s_AiDataString, "_snisemi_") ~= nil then
		m_Logger:Write("auto sniper")
		s_FireDuration = 0.2
		s_FirePause = 0.3
		s_DelayedShot = true
		if self.type == WeaponTypes.None then
			self.type = WeaponTypes.Sniper
		end
	elseif string.find(self.name, "AN94") ~= nil
		or string.find(self.name, "KH2002") ~= nil
		or string.find(self.name, "M16-Burst") ~= nil
	then
		m_Logger:Write("semi auto rifles")
		s_FireDuration = 0.1
		s_FirePause = 0.1
		s_DelayedShot = true
		if self.type == WeaponTypes.None then
			self.type = WeaponTypes.Assault
		end
	elseif string.find(s_AiDataString, "_rif_") ~= nil then
		m_Logger:Write("rifle")
		s_FireDuration = 0.5
		s_FirePause = 0.3
		s_DelayedShot = false
		if self.type == WeaponTypes.None then
			self.type = WeaponTypes.Assault
		end
	elseif string.find(s_AiDataString, "_shg_") ~= nil then
		m_Logger:Write("shotgun")
		s_FireDuration = 0.2
		s_FirePause = 0.2
		s_DelayedShot = false
		if self.type == WeaponTypes.None then
			self.type = WeaponTypes.Shotgun
		end
	elseif string.find(s_AiDataString, "_smg_") ~= nil then
		m_Logger:Write("PDW")
		s_FireDuration = 0.3
		s_FirePause = 0.2
		s_DelayedShot = false
		if self.type == WeaponTypes.None then
			self.type = WeaponTypes.PDW
		end
	elseif string.find(s_AiDataString, "_hg_") ~= nil or string.find(self.name, "MP443") ~= nil then -- "MP443 has no AI data".
		m_Logger:Write("pistol")
		s_FireDuration = 0.1
		s_FirePause = 0.2
		s_DelayedShot = false
		if self.type == WeaponTypes.None then
			self.type = WeaponTypes.Pistol
		end
	elseif string.find(s_AiDataString, "_kni_") ~= nil then
		m_Logger:Write("knife")
		s_FireDuration = 0.2
		s_FirePause = 0.2
		s_DelayedShot = false
		if self.type == WeaponTypes.None then
			self.type = WeaponTypes.Knife
		end
	elseif string.find(s_AiDataString, "_at_") ~= nil then
		m_Logger:Write("Rocket")
		s_FireDuration = 0.2
		s_FirePause = 0.3
		s_DelayedShot = true
		if self.type == WeaponTypes.None then
			self.type = WeaponTypes.Rocket
		end
	elseif string.find(s_AiDataString, "_hgr_") ~= nil then
		m_Logger:Write("Grenade")
		s_FireDuration = 0.2
		s_FirePause = 0.2
		s_DelayedShot = false
		if self.type == WeaponTypes.None then
			self.type = WeaponTypes.Grenade
		end
	elseif string.find(s_AiDataString, "_rgl_") ~= nil then
		m_Logger:Write("NadeLauncher")
		s_FireDuration = 0.2
		s_FirePause = 0.2
		s_DelayedShot = false
		if self.type == WeaponTypes.None then
			self.type = WeaponTypes.NadeLauncher
		end
	elseif self.type == WeaponTypes.Torch or self.type == WeaponTypes.Claymore or self.type == WeaponTypes.C4 or
		self.type == WeaponTypes.Tugs or self.type == WeaponTypes.Beacon or self.type == WeaponTypes.MissileAir or
		self.type == WeaponTypes.MissileLand then
		m_Logger:Write("other stuff")
		s_FireDuration = 0.2
		s_FirePause = 0.2
		s_DelayedShot = false
	else
		m_Logger:Warning("No data found for " .. self.name .. ': ' .. tostring(s_AiData.name))
		s_FireDuration = 0.2
		s_FirePause = 0.2
		s_DelayedShot = false
	end

	-- Set before the checks of the projectile: grenades (and other non-bullets) need them as well. Without them the
	-- fire-button is held all the time, and a grenade is never thrown.
	self.fireCycle = s_FireDuration -- aiData.minBurstCoolDownTime
	self.pauseCycle = s_FirePause -- (aiData.maxBurstCoolDownTime + aiData.minBurstCoolDownTime) / 2
	self.delayed = s_DelayedShot

	s_BulletData, s_Success = g_EbxEditUtils:GetWritableContainer(s_FireData, 'shot.ProjectileData')

	if not s_Success then
		m_Logger:Write('No bulletData for: ' .. self.name)
		return
	end

	if not s_BulletData:Is('BulletEntityData') then
		m_Logger:Write('No bulletData for: ' .. self.name)
		return
	end

	self.damage = s_BulletData.startDamage
	self.endDamage = s_BulletData.endDamage
	self.damageFalloffStartDistance = s_BulletData.damageFalloffStartDistance
	self.damageFalloffEndDistance = s_BulletData.damageFalloffStartDistance
	self.bulletSpeed = s_FireData.shot.initialSpeed.z
	self.bulletDrop = (s_BulletData.gravity or 0.0) * -1
	---@type integer
	self.reload = math.floor(s_FireData.ammo.magazineCapacity * 0.2)
	self.needvalues = false
end

---@param p_Unlock string|nil
---@return string
function Weapon:getResourcePath(p_Unlock)
	local s_Unl = ""

	if self.fullResource == nil then
		local s_Ext = ""

		if p_Unlock ~= nil then
			if string.starts(p_Unlock, 'Weapons/') then
				return p_Unlock
			end

			s_Unl = "_" .. p_Unlock
		end

		if self.extension ~= '' then
			s_Ext = self.extension .. "_"
		end

		return "Weapons/" .. s_Ext .. self.name .. "/U_" .. self.name .. s_Unl
	else
		if p_Unlock ~= nil then
			if string.starts(p_Unlock, 'Weapons/') then
				return p_Unlock
			end

			s_Unl = "_" .. p_Unlock
		end

		return self.fullResource .. s_Unl
	end
end

---@return string[]
function Weapon:getAllAttachments()
	---@type string[]
	local s_AttachmentList = {}

	for l_Index = 1, #self.unlocks do
		local l_Attachment = self.unlocks[l_Index]
		s_AttachmentList[#s_AttachmentList + 1] = self:getResourcePath(l_Attachment)
	end

	return s_AttachmentList
end

-- Blueprint leaf names whose unlock asset follows neither rule below (stock BF3 data).
local UNLOCK_NAME_ALIASES = {
	Remington870MCS = '870',
	Model_98B = 'M98B',
	Saiga_20K = 'SAIGA_20K',
	RPK = 'RPK-74M',
	FIM92A = 'FIM92',
}

---The unlock-asset paths a soldier weapon's blueprint can belong to, most likely first, without duplicates.
---A SoldierWeapon's name is the blueprint ('Weapons/AK74M/AK74', 'Weapons/M4A1/M4A1', 'Weapons/XP1_MG36/MG36'); the
---unlock asset fun-bots learns stats from sits next to it, but its name is the leaf for most weapons
---('Weapons/M4A1/U_M4A1'), the folder for some ('Weapons/AK74M/U_AK74M', 'Weapons/MK11/U_MK11') and neither for a few
---(aliases above). Only one of them exists; the caller tries them in order.
---@param p_SoldierWeaponName string
---@return string[] paths
---@return string leaf the blueprint's own name ('AK74')
function Weapon.unlockPathsOf(p_SoldierWeaponName)
	local s_Parts = {}
	for l_Part in string.gmatch(tostring(p_SoldierWeaponName or ''), '[^/]+') do
		s_Parts[#s_Parts + 1] = l_Part
	end
	local s_Leaf = (s_Parts[#s_Parts] or ''):gsub('^U_', '')
	if s_Leaf == '' then
		return {}, ''
	end
	local s_Folder = #s_Parts >= 2 and s_Parts[#s_Parts - 1] or nil
	local s_Dir = table.concat(s_Parts, '/', 1, math.max(#s_Parts - 1, 0))
	if s_Dir == '' then
		s_Dir = 'Weapons/' .. s_Leaf
		s_Folder = s_Leaf
	end

	local s_Paths, s_Seen = {}, {}
	local function add(p_Name)
		local s_Path = s_Dir .. '/U_' .. p_Name
		if not s_Seen[s_Path] then
			s_Seen[s_Path] = true
			s_Paths[#s_Paths + 1] = s_Path
		end
	end
	add(s_Leaf)
	if s_Folder ~= nil then
		add((s_Folder:gsub('^XP%d+_', '')))
	end
	if UNLOCK_NAME_ALIASES[s_Leaf] then
		add(UNLOCK_NAME_ALIASES[s_Leaf])
	end
	return s_Paths, s_Leaf
end

---A weapon learned from the unlock asset of a soldier weapon's blueprint: the first candidate path that exists.
---@param p_SoldierWeaponName string the SoldierWeapon's name ('Weapons/AK74M/AK74')
---@param p_Type WeaponTypes type to assume (learnStatsValues refines WeaponTypes.None from the AI data)
---@param p_Exists? fun(p_Path: string): boolean asset lookup; the ResourceManager by default (tests pass a stub)
---@return Weapon? weapon nil when no candidate exists
---@return string pathOrReason the resolved unlock path, or why none resolved
function Weapon.fromSoldierWeapon(p_SoldierWeaponName, p_Type, p_Exists)
	local s_Exists = p_Exists or function(p_Path)
		return ResourceManager:SearchForDataContainer(p_Path) ~= nil
	end
	local s_Paths, s_Leaf = Weapon.unlockPathsOf(p_SoldierWeaponName)
	for _, l_Path in ipairs(s_Paths) do
		if s_Exists(l_Path) then
			local s_Weapon = Weapon(s_Leaf, '', {}, p_Type, l_Path)
			s_Weapon:learnStatsValues()
			return s_Weapon, l_Path
		end
	end
	return nil, 'no unlock asset among ' .. table.concat(s_Paths, ', ')
end

return Weapon
