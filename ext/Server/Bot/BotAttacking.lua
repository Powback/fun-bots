---@type Utilities
local m_Utilities = require('__shared/Utilities')
---@type Vehicles
local m_Vehicles = require("Vehicles")
---@type ServerRaycasts
local m_ServerRaycasts = require('ServerRaycasts')

-- Always on: it writes one line per bot per AT_LOG_INTERVAL at most (the rocket pick against a vehicle).
local m_Logger = Logger('BotAttacking', true)

local GRAVITY = 9.81
-- Number of raycasts along the flight-path of a grenade.
local GRENADE_ARC_SEGMENTS = 4
-- Seconds between two "AT: ... fires ..." lines of the same bot.
local AT_LOG_INTERVAL = 30.0

---The soldier weapon that is the bot's launcher: the slot the kit put it in (another mod's kit: e.g. slot 2, read by
---BotSpawner:ReadWeaponsFromSoldier), else fun-bots' own gadget slot 3.
---@param p_Bot Bot
---@param p_Weapons SoldierWeapon[]
---@return SoldierWeapon?
local function _Launcher(p_Bot, p_Weapons)
	return p_Weapons[(p_Bot.m_PrimaryGadgetSlot or WeaponSlot.WeaponSlot_2) + 1]
end

local MATE_LANE = 0.8         -- metres beside the line of fire a teammate is in it...
local MATE_LANE_NEAR = 0.4    -- ... next to the shooter, whose shots have not spread there; it widens by MATE_LANE_GROWS a metre
local MATE_LANE_GROWS = 0.05
local ROCKET_LANE = 1.2       -- ... of a rocket, from the muzzle on: it goes off at the shoulder of the man in front
local MATE_FAR = 40.0         -- metres from which on the lane widens again, by MATE_FAR_GROWS a metre: the aim error
local MATE_FAR_GROWS = 0.01
local MATE_RANGE = 150.0      -- metres: farther ones are left to luck
local MATE_BEHIND = 10.0      -- metres behind the enemy: what misses him flies on. Not with an enemy nearer than that
local MATE_STEP = 0.2         -- seconds: a teammate who runs is also in the lane where he will be then
local BLAST_BEHIND = 15.0     -- metres behind the target a rocket that misses it goes off
local MATE_CHECK = 0.15       -- seconds one answer holds
local BLAST_RANGE = 8.0       -- metres round the target a rocket hurts; nearer than twice that it is not fired

---Is it a weapon whose shot explodes?
---@param p_Weapon Weapon|nil
function Bot:IsBlastWeapon(p_Weapon)
	local s_Type = p_Weapon ~= nil and p_Weapon.type or nil
	return s_Type ~= nil and (s_Type == WeaponTypes.Rocket or s_Type == WeaponTypes.MissileAir or s_Type == WeaponTypes.MissileLand
		or s_Type == WeaponTypes.NadeLauncher)
end

---Half the width of the line of fire p_Along metres from the shooter. With the full width from the muzzle on, a squad that
---stood close together in a building held its fire at an enemy two metres away for minutes.
local function _Lane(p_Along, p_Blast)
	if p_Blast then return ROCKET_LANE end
	return math.min(MATE_LANE, MATE_LANE_NEAR + MATE_LANE_GROWS * p_Along) + math.max(0.0, p_Along - MATE_FAR) * MATE_FAR_GROWS
end

---Is a teammate p_Side metres beside the line in the lane, or about to run into it? p_X, p_Z: the direction p_Side counts in.
local function _InLane(p_Soldier, p_Side, p_X, p_Z, p_Lane)
	if math.abs(p_Side) < p_Lane then return true end
	if math.abs(p_Side) > p_Lane + 8.0 * MATE_STEP then return false end
	local s_Velocity = p_Soldier.velocity
	local s_Then = p_Side + (s_Velocity.x * p_X + s_Velocity.z * p_Z) * MATE_STEP
	return math.abs(s_Then) < p_Lane or s_Then * p_Side < 0.0
end

---Is there something solid in front of the muzzle, near enough that a rocket hurts the one who fires it and those beside
---him? The target can be in sight past a corner or over a sill the launcher points at: four of five mates a rocket took
---stood 2 to 3 m from the shooter.
local function _MuzzleBlocked(p_From, p_X, p_Y, p_Z)
	for _, l_Height in ipairs({ 1.5, 1.1 }) do
		local s_Ok, s_Hits = pcall(function()
			return RaycastManager:CollisionRaycast(Vec3(p_From.x, p_From.y + l_Height, p_From.z),
				Vec3(p_From.x + p_X * BLAST_RANGE, p_From.y + l_Height + p_Y * BLAST_RANGE, p_From.z + p_Z * BLAST_RANGE), 1, 0,
				RayCastFlags.DontCheckWater | RayCastFlags.DontCheckCharacter | RayCastFlags.DontCheckRagdoll)
		end)
		if s_Ok and s_Hits ~= nil and #s_Hits > 0 then return true end
	end
	return false
end

---Does an enemy on foot stand right in front of the launcher? The rocket meant for a tank 120 m away hit him.
local function _EnemyAtMuzzle(p_Player, p_From, p_X, p_Y, p_Z)
	for _, l_Player in pairs(PlayerManager:GetPlayers()) do
		if l_Player.teamId ~= p_Player.teamId and l_Player.soldier ~= nil then
			local s_Pos = l_Player.soldier.worldTransform.trans
			local s_Dx, s_Dz = s_Pos.x - p_From.x, s_Pos.z - p_From.z
			local s_Along = s_Dx * p_X + s_Dz * p_Z
			if s_Along > 0.2 and s_Along < BLAST_RANGE and math.abs(s_Dx * p_Z - s_Dz * p_X) < ROCKET_LANE
				and math.abs(s_Pos.y - p_From.y - p_Y * s_Along) < 1.6 then
				return true
			end
		end
	end
	return false
end

---Does a teammate on foot stand in the line of fire from the bot to p_Target, or where the gun points now (a bot that
---still turns to its target fires on the way)? With friendly fire on (RealityMod) one down in nine came from a
---teammate 1 to 6 m behind. A rocket: is one near the target?
---@param p_Target Vec3
---@param p_Range? number metres looked at, at most
---@return boolean
function Bot:IsMateInFire(p_Target, p_Range)
	local s_Now = m_Utilities:GetTime()
	if self._MateFireAt ~= nil and s_Now - self._MateFireAt < MATE_CHECK and s_Now >= self._MateFireAt then return self._MateFire end
	local s_From = self.m_Player.soldier.worldTransform.trans
	local s_X, s_Y, s_Z = p_Target.x - s_From.x, p_Target.y - s_From.y, p_Target.z - s_From.z
	local s_Length = math.max(0.01, math.sqrt(s_X * s_X + s_Z * s_Z))
	local s_Range = p_Range ~= nil and math.min(s_Length, p_Range) or math.min(s_Length + (s_Length > MATE_BEHIND and MATE_BEHIND or 0.0), MATE_RANGE)
	local s_Yaw = self.m_Input ~= nil and self.m_Input.authoritativeAimingYaw or nil
	local s_AimX = s_Yaw ~= nil and -math.sin(s_Yaw) or s_X / s_Length
	local s_AimZ = s_Yaw ~= nil and math.cos(s_Yaw) or s_Z / s_Length
	local s_Blast = self:IsBlastWeapon(self.m_ActiveWeapon)
	self._MateFireAt, self._MateFire = s_Now, s_Blast and (s_Length < 2.0 * BLAST_RANGE or _MuzzleBlocked(s_From, s_AimX, s_Y / s_Length, s_AimZ)
		or _EnemyAtMuzzle(self.m_Player, s_From, s_AimX, s_Y / s_Length, s_AimZ))
	if self._MateFire then return true end
	for _, l_Player in pairs(PlayerManager:GetPlayersByTeam(self.m_Player.teamId)) do
		if l_Player ~= self.m_Player and l_Player.soldier ~= nil then
			local s_Pos = l_Player.soldier.worldTransform.trans
			local s_Dx, s_Dz = s_Pos.x - s_From.x, s_Pos.z - s_From.z
			local s_Along = (s_Dx * s_X + s_Dz * s_Z) / s_Length
			local s_AimAlong = s_Dx * s_AimX + s_Dz * s_AimZ
			local s_Side, s_AimSide = (s_Dx * s_Z - s_Dz * s_X) / s_Length, s_Dx * s_AimZ - s_Dz * s_AimX
			if s_Along > 0.2 and s_Along < s_Range and _InLane(l_Player.soldier, s_Side, s_Z / s_Length, -s_X / s_Length, _Lane(s_Along, s_Blast))
				and math.abs(s_Pos.y - s_From.y - s_Y * s_Along / s_Length) < 1.6
				or s_AimAlong > 0.2 and s_AimAlong < s_Range and _InLane(l_Player.soldier, s_AimSide, s_AimZ, -s_AimX, _Lane(s_AimAlong, s_Blast))
				and math.abs(s_Pos.y - s_From.y - s_Y * s_AimAlong / s_Length) < 1.6
				-- near the target of a rocket, or near the way of one that misses it
				or s_Blast and s_Side ^ 2 + math.max(s_Length - s_Along, s_Along - s_Length - BLAST_BEHIND, 0.0) ^ 2 < BLAST_RANGE ^ 2 then
				self._MateFire = true
				break
			end
		end
	end
	return self._MateFire
end

local function _Fire(p_Bot)
	local s_Target = p_Bot._ShootPlayer and p_Bot._ShootPlayer.soldier
	if s_Target ~= nil and p_Bot:IsMateInFire(s_Target.worldTransform.trans) then return end
	p_Bot._SoundTimer = 0.0
	p_Bot:_SetInput(EntryInputActionEnum.EIAFire, 1)
end

---@param p_Bot Bot
local function _StartGrenade(p_Bot)
	p_Bot._ActiveAction = BotActionFlags.GrenadeActive
	p_Bot._GrenadeTimer = 0.0
end

-- Checks the flight-path of the grenade for obstacles (ceilings, roofs over the target, ...).
---@param p_Soldier SoldierEntity
---@param p_Pitch number
---@param p_DiffX number horizontal difference to the target
---@param p_DiffZ number
---@param p_Distance number horizontal distance to the target
---@return boolean
local function _IsGrenadeArcFree(p_Soldier, p_Pitch, p_DiffX, p_DiffZ, p_Distance)
	local s_Eye = p_Soldier.worldTransform.trans:Clone()
	s_Eye.y = s_Eye.y + m_Utilities:getTargetHeight(p_Soldier, false, false)

	local s_SpeedHorizontal = Registry.BOT.GRENADE_THROW_SPEED * math.cos(p_Pitch)
	local s_SpeedVertical = Registry.BOT.GRENADE_THROW_SPEED * math.sin(p_Pitch)
	local s_FlightTime = p_Distance / s_SpeedHorizontal
	local s_DirX = p_DiffX / p_Distance
	local s_DirZ = p_DiffZ / p_Distance

	local s_From = s_Eye
	for l_Segment = 1, GRENADE_ARC_SEGMENTS do
		local s_Time = s_FlightTime * l_Segment / GRENADE_ARC_SEGMENTS
		local s_Horizontal = s_SpeedHorizontal * s_Time
		local s_To = Vec3(
			s_Eye.x + s_DirX * s_Horizontal,
			s_Eye.y + s_SpeedVertical * s_Time - 0.5 * GRAVITY * s_Time * s_Time,
			s_Eye.z + s_DirZ * s_Horizontal)
		if not m_ServerRaycasts:CheckSight(s_From, s_To, false, nil, 'grenade') then
			return false
		end
		s_From = s_To
	end

	return true
end

-- Decides if the bot throws a grenade at the last known position of the target.
---@param p_Bot Bot
---@param p_Soldier SoldierEntity
---@param p_Weapons SoldierWeapon[]
---@return boolean
local function _ShouldThrowGrenade(p_Bot, p_Soldier, p_Weapons)
	local s_LastSeen = p_Bot._LastSeenPosition
	if s_LastSeen == nil or p_Bot.m_Grenade == nil then
		p_Bot._GrenadeTried = true
		return false
	end

	-- Grenades are not refilled during an attack, so no need to check again.
	local s_Grenade = p_Weapons[7]
	if not s_Grenade or s_Grenade.primaryAmmo <= 0 then
		p_Bot._GrenadeTried = true
		return false
	end

	local s_Trans = p_Soldier.worldTransform.trans
	local s_DiffX = s_LastSeen.x - s_Trans.x
	local s_DiffZ = s_LastSeen.z - s_Trans.z
	local s_Distance = math.sqrt(s_DiffX * s_DiffX + s_DiffZ * s_DiffZ)
	if s_Distance <= Registry.BOT.MIN_DISTANCE_NADE then
		return false
	end

	local s_Pitch = p_Bot:GetGrenadePitch(s_Distance, s_LastSeen.y - s_Trans.y)
	if s_Pitch == nil then -- Out of reach.
		return false
	end

	-- Only decide once per attack. The raycasts are only done after that.
	p_Bot._GrenadeTried = true

	local s_ProbabilityGrenade = Registry.BOT.PROBABILITY_THROW_GRENADE
	if p_Bot.m_Behavior == BotBehavior.LovesExplosives then
		s_ProbabilityGrenade = Registry.BOT.PROBABILITY_THROW_GRENADE_PRIO
	end
	if not m_Utilities:CheckProbability(s_ProbabilityGrenade) then
		return false
	end

	return _IsGrenadeArcFree(p_Soldier, s_Pitch, s_DiffX, s_DiffZ, s_Distance)
end

---@param p_DeltaTime number
---@param p_Bot Bot
local function _ReviveAttackingAction(p_DeltaTime, p_Bot)
	-- Soldier alive again.
	if not p_Bot._ShootPlayer.corpse or p_Bot._ShootPlayer.corpse.isDead then
		p_Bot._WeaponToUse = BotWeapons.Primary
		p_Bot._TargetPitch = 0.0
		p_Bot:AbortAttack()
		p_Bot:_ResetActionFlag(BotActionFlags.ReviveActive)
		return
	end

	-- Revive.
	p_Bot._ShootModeTimer = p_Bot._ShootModeTimer - p_DeltaTime
	p_Bot.m_ActiveMoveMode = BotMoveModes.ReviveC4 -- Movement-mode : revive.
	p_Bot._ReloadTimer = 0.0                    -- Reset reloading.

	-- Check for revive if close.
	if p_Bot._ShootPlayer.corpse.worldTransform.trans:Distance(p_Bot.m_Player.soldier.worldTransform.trans) < 3 then
		if p_Bot._ShotTimer >= (p_Bot.m_ActiveWeapon.fireCycle + p_Bot.m_ActiveWeapon.pauseCycle) then
			p_Bot._ShotTimer = 0.0
		end

		if p_Bot._ShotTimer <= p_Bot.m_ActiveWeapon.fireCycle then
			p_Bot:_SetInput(EntryInputActionEnum.EIAFire, 1)
		end
	else
		p_Bot._ShotTimer = 0.0
	end

	p_Bot._ShotTimer = p_Bot._ShotTimer + p_DeltaTime

	-- Trace way back.
	if p_Bot._ShootTraceTimer > Registry.BOT.TRACE_DELTA_SHOOTING then
		-- Create a Trace to find way back.
		p_Bot._ShootTraceTimer = 0.0
		local s_Point = {
			Position = p_Bot.m_Player.soldier.worldTransform.trans:Clone(),
			SpeedMode = BotMoveSpeeds.Sprint, -- 0 = wait, 1 = prone, 2 = crouch, 3 = walk, 4 run
			ExtraMode = 0,
			OptValue = 0,
		}

		p_Bot._ShootWayPoints[#p_Bot._ShootWayPoints + 1] = s_Point
		if p_Bot.m_KnifeMode and p_Bot._ShootPlayer.soldier then
			local s_Trans = p_Bot._ShootPlayer.soldier.worldTransform.trans:Clone()
			if (#p_Bot._KnifeWayPositions == 0 or s_Trans:Distance(p_Bot._KnifeWayPositions[#p_Bot._KnifeWayPositions]) > Registry.BOT.TRACE_DELTA_SHOOTING) then
				p_Bot._KnifeWayPositions[#p_Bot._KnifeWayPositions + 1] = s_Trans
			end
		end
	end

	p_Bot._ShootTraceTimer = p_Bot._ShootTraceTimer + p_DeltaTime
end

---@param p_DeltaTime number
---@param p_Bot Bot
local function _EnterVehicleAttackingAction(p_DeltaTime, p_Bot)
	p_Bot._ShootModeTimer = p_Bot._ShootModeTimer - p_DeltaTime
	p_Bot.m_ActiveMoveMode = BotMoveModes.ReviveC4 -- Movement-mode : revive.
	if not p_Bot._ShootPlayer.soldier then
		p_Bot._TargetPitch = 0.0
		p_Bot:AbortAttack()
		p_Bot:_ResetActionFlag(BotActionFlags.EnterVehicleActive)
		return
	end
	-- Check for enter of vehicle if close.
	if p_Bot._ShootPlayer.soldier.worldTransform.trans:Distance(p_Bot.m_Player.soldier.worldTransform.trans) < 5 then
		p_Bot:_EnterVehicle(true)
		p_Bot._TargetPitch = 0.0
		p_Bot:AbortAttack()
		p_Bot:_ResetActionFlag(BotActionFlags.EnterVehicleActive)
	end

	-- Abort this after some time.
	if p_Bot._ShootModeTimer <= 0.0 then
		p_Bot._TargetPitch = 0.0
		p_Bot:AbortAttack()
		p_Bot:_ResetActionFlag(BotActionFlags.EnterVehicleActive)
	end
end

---@param p_DeltaTime number
---@param p_Bot Bot
local function _RepairAttackingAction(p_DeltaTime, p_Bot)
	p_Bot._ShootModeTimer = p_Bot._ShootModeTimer - p_DeltaTime
	p_Bot.m_ActiveMoveMode = BotMoveModes.ReviveC4 -- Movement-mode : repair.

	if p_Bot:UpdateRepairVehicleEntity() then
		local s_CurrentHealth = PhysicsEntity(p_Bot._RepairVehicleEntity).internalHealth

		-- Check for repair if close to vehicle.
		if p_Bot._RepairVehicleEntity.transform.trans:Distance(p_Bot.m_Player.soldier.worldTransform.trans) < 5 then
			if s_CurrentHealth ~= p_Bot._LastVehicleHealth then
				p_Bot._ShootModeTimer = 2.0 -- Continue for few seconds on progress.
			end

			p_Bot._LastVehicleHealth = s_CurrentHealth
			p_Bot._TargetPitch = 0.0
			p_Bot._AttackModeMoveTimer = 0.0 -- Don't jump any more.
			p_Bot:_SetInput(EntryInputActionEnum.EIAFire, 1)
		end
	end

	-- Abort conditions.
	if p_Bot._ShootModeTimer <= 0 or p_Bot._RepairVehicleEntity == nil then -- Abort this after some time.
		p_Bot._TargetPitch = 0.0
		p_Bot:AbortAttack()
		p_Bot:_ResetActionFlag(BotActionFlags.RepairActive)
		p_Bot._WeaponToUse = BotWeapons.Primary
	end
end

---@param p_DeltaTime number
---@param p_Bot Bot
local function _DefaultAttackingAction(p_DeltaTime, p_Bot)
	-- Every access of an engine object (soldier, weaponsComponent, weapons, input, ...) allocates.
	-- Read each one once.
	local s_TargetSoldier = p_Bot._ShootPlayer.soldier
	if not s_TargetSoldier or not p_Bot._Shoot or p_Bot._ShootModeTimer <= 0.0 then
		p_Bot._TargetPitch = 0.0
		p_Bot._WeaponToUse = BotWeapons.Primary
		p_Bot:AbortAttack()
		p_Bot:_ResetActionFlag(BotActionFlags.C4Active)
		p_Bot:_ResetActionFlag(BotActionFlags.GrenadeActive)
		return
	end

	local s_Soldier = p_Bot.m_Player.soldier
	local s_Weapons = s_Soldier.weaponsComponent.weapons

	if p_Bot._ActiveAction ~= BotActionFlags.C4Active then
		p_Bot:_SetInput(EntryInputActionEnum.EIAZoom, 1) -- Does not work yet :-/
		p_Bot.m_Input.zoomLevel = 1
	end

	if p_Bot._ActiveAction ~= BotActionFlags.GrenadeActive then
		p_Bot._ShootModeTimer = p_Bot._ShootModeTimer - p_DeltaTime
	end

	p_Bot._ReloadTimer = 0.0 -- Reset reloading.

	-- Check for melee attack.
	if Registry.COMMON.USE_BUGGED_HITBOXES and Config.MeleeAttackIfClose and p_Bot._ActiveAction ~= BotActionFlags.MeleeActive
		and p_Bot._MeleeCooldownTimer <= 0.0
		and s_TargetSoldier.worldTransform.trans:Distance(s_Soldier.worldTransform.trans) < 2 then
		p_Bot._ActiveAction = BotActionFlags.MeleeActive
		p_Bot.m_ActiveWeapon = p_Bot.m_Knife

		p_Bot:_SetInput(EntryInputActionEnum.EIASelectWeapon7, 1)
		p_Bot:_SetInput(EntryInputActionEnum.EIAQuicktimeFastMelee, 1)
		p_Bot:_SetInput(EntryInputActionEnum.EIAMeleeAttack, 1)
		p_Bot._MeleeCooldownTimer = Registry.BOT.MELEE_ATTACK_COOLDOWN
	else
		if p_Bot._MeleeCooldownTimer < 0.0 then
			p_Bot._MeleeCooldownTimer = 0.0
		elseif p_Bot._MeleeCooldownTimer > 0.0 then
			p_Bot._MeleeCooldownTimer = p_Bot._MeleeCooldownTimer - p_DeltaTime
			if p_Bot._MeleeCooldownTimer < (Registry.BOT.MELEE_ATTACK_COOLDOWN - 0.8) then
				p_Bot:_ResetActionFlag(BotActionFlags.MeleeActive)
			else
				p_Bot:_SetInput(EntryInputActionEnum.EIAFire, 1)
			end
		end
	end

	if p_Bot._ActiveAction == BotActionFlags.GrenadeActive then -- Throw grenade.
		p_Bot._GrenadeTimer = p_Bot._GrenadeTimer + p_DeltaTime
		local s_Grenade = s_Weapons[7]
		-- Thrown, or give up if the throw does not happen.
		if not s_Grenade or s_Grenade.primaryAmmo <= 0 or p_Bot._GrenadeTimer > Registry.BOT.GRENADE_THROW_TIMEOUT then
			p_Bot:_ResetActionFlag(BotActionFlags.GrenadeActive)
		end
	end

	-- Target in vehicle.
	if p_Bot._ShootPlayerVehicleType ~= VehicleTypes.NoVehicle then
		local s_AttackMode = m_Vehicles:CheckForVehicleAttack(p_Bot._ShootPlayerVehicleType, p_Bot)

		if s_AttackMode ~= VehicleAttackModes.NoAttack then
			if s_AttackMode == VehicleAttackModes.AttackWithNade then -- Grenade.
				_StartGrenade(p_Bot)
			elseif s_AttackMode == VehicleAttackModes.AttackWithRocket or
				s_AttackMode == VehicleAttackModes.AttackWithMissileAir or
				s_AttackMode == VehicleAttackModes.AttackWithMissileLand then -- Rockets and missiles.
				p_Bot._WeaponToUse = BotWeapons.Gadget1

				local s_Launcher = _Launcher(p_Bot, s_Weapons)
				if s_Launcher and s_Launcher.secondaryAmmo <= 0 then
					s_Launcher.secondaryAmmo = 3
					p_Bot._RocketCooldownTimer = Registry.BOT.ROCKET_RELOAD_COOLDOWN
					p_Bot._WeaponToUse = BotWeapons.Primary
				else
					local s_Now = Utilities:GetTime()
					if (p_Bot._AtLogTime or -AT_LOG_INTERVAL) + AT_LOG_INTERVAL <= s_Now then
						p_Bot._AtLogTime = s_Now
						m_Logger:Write('AT: ' .. tostring(p_Bot.m_Player.name) .. ' fires ' ..
							tostring(p_Bot.m_PrimaryGadget and p_Bot.m_PrimaryGadget.name) .. ' at ' ..
							tostring(m_Vehicles:GetVehicleName(p_Bot._ShootPlayer)) .. ' at ' ..
							math.floor(p_Bot._DistanceToPlayer + 0.5) .. ' m')
					end
				end
			elseif s_AttackMode == VehicleAttackModes.AttackWithC4 and p_Bot._ChaseCooldown > Utilities:GetTime() then
				-- Ran after the vehicle too long with C4 (StateAttacking): the primary weapon for a while.
				p_Bot._WeaponToUse = BotWeapons.Primary
			elseif s_AttackMode == VehicleAttackModes.AttackWithC4 then -- C4
				p_Bot._WeaponToUse = BotWeapons.Gadget2
				p_Bot._ActiveAction = BotActionFlags.C4Active
			elseif s_AttackMode == VehicleAttackModes.AttackWithRifle then
				local s_Primary = p_Bot._ActiveAction ~= BotActionFlags.GrenadeActive and s_Weapons[1]
				if s_Primary then
					if s_Primary.primaryAmmo == 0 then
						p_Bot._WeaponToUse = BotWeapons.Pistol
					else
						p_Bot._WeaponToUse = BotWeapons.Primary
					end
				end
			end
		else
			p_Bot._ShootModeTimer = 0.0 -- End attack.
		end
	else
		-- Target not in vehicle.
		-- Refill rockets if empty.
		if p_Bot.m_ActiveWeapon and p_Bot.m_ActiveWeapon.type == WeaponTypes.Rocket and not Globals.IsGm then
			local s_Launcher = _Launcher(p_Bot, s_Weapons)
			if s_Launcher and s_Launcher.secondaryAmmo <= 0 then
				s_Launcher.secondaryAmmo = 3
				p_Bot._RocketCooldownTimer = Registry.BOT.ROCKET_RELOAD_COOLDOWN
				p_Bot._WeaponToUse = BotWeapons.Primary
			end
		end
		if p_Bot.m_KnifeMode or p_Bot._ActiveAction == BotActionFlags.MeleeActive then
			p_Bot._WeaponToUse = BotWeapons.Knife
		elseif Globals.IsGm then
			p_Bot._WeaponToUse = BotWeapons.Primary
		else
			if p_Bot._ActiveAction ~= BotActionFlags.GrenadeActive then
				-- Check to use pistol.
				local s_Primary = s_Weapons[1]
				if s_Primary then
					if p_Bot._DistanceToPlayer <= Config.MaxShootDistancePistol and
						(s_Primary.primaryAmmo == 0 or
							p_Bot.m_Behavior == BotBehavior.LovesPistols)
					then
						p_Bot._WeaponToUse = BotWeapons.Pistol
					else
						if p_Bot.m_ActiveWeapon.type ~= WeaponTypes.Rocket then
							p_Bot._WeaponToUse = BotWeapons.Primary
							-- Check to use rocket.
							local s_TargetTimeValueRocket = p_Bot._ActiveShootDuration * 0.4 -- after 60 % of attack-time
							local s_ProbabilityRocket = Registry.BOT.PROBABILITY_SHOOT_ROCKET
							if p_Bot.m_Behavior == BotBehavior.LovesExplosives then
								s_ProbabilityRocket = Registry.BOT.PROBABILITY_SHOOT_ROCKET_PRIO
							end
							if (p_Bot._ShootModeTimer <= (s_TargetTimeValueRocket + 0.001)) and
								(p_Bot._ShootModeTimer >= (s_TargetTimeValueRocket - p_DeltaTime - 0.001)) and
								p_Bot.m_PrimaryGadget ~= nil and p_Bot.m_PrimaryGadget.type == WeaponTypes.Rocket and
								p_Bot._RocketCooldownTimer <= 0.0 and
								m_Utilities:CheckProbability(s_ProbabilityRocket)
							then
								p_Bot._WeaponToUse = BotWeapons.Gadget1
							end
						end
					end
				end
			end
			-- Throw a grenade at the last known position, when the target is out of sight for a while.
			-- Every sighting resets the shoot-mode-timer, so the elapsed time is the time since the last sighting.
			-- Cheap checks first: engine objects are only read, once all of them pass.
			if Config.BotsThrowGrenades and p_Bot._ActiveAction ~= BotActionFlags.GrenadeActive then
				if Config.BotWeapon == BotWeapons.Grenade then
					local s_Grenade = p_Bot.m_Grenade ~= nil and s_Weapons[7]
					if s_Grenade and s_Grenade.primaryAmmo > 0 then
						_StartGrenade(p_Bot)
					end
				elseif not p_Bot._GrenadeTried and p_Bot._WeaponToUse ~= BotWeapons.Gadget2 and
					(p_Bot._ActiveShootDuration - p_Bot._ShootModeTimer) >= Registry.BOT.GRENADE_LOST_SIGHT_TIME and
					_ShouldThrowGrenade(p_Bot, s_Soldier, s_Weapons) then
					_StartGrenade(p_Bot)
				end
			end
		end
	end

	-- Trace way back.
	if (p_Bot.m_ActiveWeapon and p_Bot.m_ActiveWeapon.type ~= WeaponTypes.Sniper and
			p_Bot.m_ActiveWeapon.type ~= WeaponTypes.MissileAir and
			p_Bot.m_ActiveWeapon.type ~= WeaponTypes.MissileLand) or p_Bot.m_KnifeMode then
		if p_Bot._ShootTraceTimer > Registry.BOT.TRACE_DELTA_SHOOTING then
			-- Create a Trace to find way back.
			p_Bot._ShootTraceTimer = 0.0
			local s_Point = {
				Position = s_Soldier.worldTransform.trans:Clone(),
				SpeedMode = BotMoveSpeeds.Sprint, -- 0 = wait, 1 = prone, 2 = crouch, 3 = walk, 4 run
				ExtraMode = 0,
				OptValue = 0,
			}

			p_Bot._ShootWayPoints[#p_Bot._ShootWayPoints + 1] = s_Point

			if p_Bot.m_KnifeMode then
				local s_Trans = s_TargetSoldier.worldTransform.trans:Clone()
				p_Bot._KnifeWayPositions[#p_Bot._KnifeWayPositions + 1] = s_Trans
			end
		end

		p_Bot._ShootTraceTimer = p_Bot._ShootTraceTimer + p_DeltaTime
	end

	-- Shooting sequence.
	if p_Bot.m_ActiveWeapon ~= nil then
		if p_Bot.m_KnifeMode then
			-- Nothing to do.
			-- C4 Handling.
		elseif p_Bot._ActiveAction == BotActionFlags.C4Active and s_Weapons[6] then
			if s_Weapons[6].secondaryAmmo > 0 then
				if p_Bot._ShotTimer >= (p_Bot.m_ActiveWeapon.fireCycle + p_Bot.m_ActiveWeapon.pauseCycle) then
					p_Bot._ShotTimer = 0.0
				end

				if p_Bot._DistanceToPlayer < 5.0 then
					if p_Bot._ShotTimer >= p_Bot.m_ActiveWeapon.pauseCycle then
						p_Bot:_SetInput(EntryInputActionEnum.EIAZoom, 1)
					end
				end
			else
				if p_Bot._ShotTimer >= (p_Bot.m_ActiveWeapon.fireCycle + p_Bot.m_ActiveWeapon.pauseCycle) then
					-- To-do: run away from object now.
					if p_Bot._ShotTimer >= ((p_Bot.m_ActiveWeapon.fireCycle * 2) + p_Bot.m_ActiveWeapon.pauseCycle) then
						p_Bot:_SetInput(EntryInputActionEnum.EIAFire, 1)
						s_Weapons[6].secondaryAmmo = 4
						p_Bot:_ResetActionFlag(BotActionFlags.C4Active)
					end
				end
			end
		else
			if p_Bot._ShotTimer >= ((p_Bot.m_ActiveWeapon.fireCycle + p_Bot.m_ActiveWeapon.pauseCycle) * p_Bot._FireCycleModifier) then
				p_Bot._ShotTimer = 0.0
				p_Bot._FireCycleModifier = 0.8 + (math.random() * 0.8) -- between 0.8 and 1.6
			end

			if p_Bot._ShotTimer >= 0.0 and p_Bot._ActiveAction ~= BotActionFlags.MeleeActive then
				if p_Bot.m_ActiveWeapon.delayed == false then
					if p_Bot._ShotTimer <= (p_Bot.m_ActiveWeapon.fireCycle * p_Bot._FireCycleModifier) then
						_Fire(p_Bot)
					end
				else -- Start with pause Cycle.
					if p_Bot._ShotTimer >= (p_Bot.m_ActiveWeapon.pauseCycle * p_Bot._FireCycleModifier) then
						_Fire(p_Bot)
					end
				end
			end
		end

		p_Bot._ShotTimer = p_Bot._ShotTimer + p_DeltaTime
		p_Bot._SoundTimer = math.min(p_Bot._SoundTimer + p_DeltaTime, 30.0)
	end
end

---@param p_DeltaTime number
function Bot:UpdateAttacking(p_DeltaTime)
	-- Reset if enemy is dead or attack is disabled.
	if not self._ShootPlayer then
		self:AbortAttack()
		return
	end

	if self._ActiveAction == BotActionFlags.ReviveActive then
		_ReviveAttackingAction(p_DeltaTime, self)
	elseif self._ActiveAction == BotActionFlags.EnterVehicleActive then
		_EnterVehicleAttackingAction(p_DeltaTime, self)
	elseif self._ActiveAction == BotActionFlags.RepairActive then
		_RepairAttackingAction(p_DeltaTime, self)
	else
		_DefaultAttackingAction(p_DeltaTime, self)
	end
end
