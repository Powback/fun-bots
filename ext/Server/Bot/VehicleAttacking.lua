---@class VehicleAttacking
---@overload fun():VehicleAttacking
VehicleAttacking = class('VehicleAttacking')

---@type Utilities
local m_Utilities = require('__shared/Utilities')
---@type Vehicles
local m_Vehicles = require("Vehicles")

function VehicleAttacking:__init()
	-- Nothing to do.
end

---@param p_DeltaTime number
---@param p_Bot Bot
function VehicleAttacking:UpdateAttackingVehicle(p_DeltaTime, p_Bot)
	if p_Bot._ShootPlayer.soldier ~= nil and p_Bot._Shoot then
		-- jets should only attack other vehicles for now
		if m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.Plane) and p_Bot._ShootPlayerVehicleType == VehicleTypes.NoVehicle then
			p_Bot:AbortAttack()
		end

		if (p_Bot._ShootModeTimer > 0) then -- Three times the default duration.
			p_Bot._ShootModeTimer = p_Bot._ShootModeTimer - p_DeltaTime

			-- Get amount of weapon slots.
			local s_WeaponSlots = m_Vehicles:GetAvailableWeaponSlots(p_Bot.m_ActiveVehicle, p_Bot.m_Player.controlledEntryId)

			p_Bot._ReloadTimer = 0.0 -- Reset reloading.

			if p_Bot._ShootPlayerVehicleType ~= VehicleTypes.NoVehicle then
				local s_AttackMode = m_Vehicles:CheckForVehicleAttack(p_Bot._ShootPlayerVehicleType, p_Bot)

				if s_AttackMode ~= VehicleAttackModes.NoAttack then
					if s_WeaponSlots > 1 then
						-- To-do more logic depending on vehicle and distance.
						-- Chopper on Plane / Chopper → weapon 2 (seaker).
						if m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.Chopper) then
							if p_Bot.m_Player.controlledEntryId == 0
								and m_Vehicles:IsAirVehicleType(p_Bot._ShootPlayerVehicleType)
							then
								p_Bot._VehicleWeaponSlotToUse = 2
							elseif p_Bot.m_Player.controlledEntryId == 1 and
								(p_Bot._ShootPlayerVehicleType == VehicleTypes.Tank
									or p_Bot._ShootPlayerVehicleType == VehicleTypes.IFV
									or p_Bot._ShootPlayerVehicleType == VehicleTypes.MobileArtillery
									or p_Bot._ShootPlayerVehicleType == VehicleTypes.AntiAir
									or p_Bot._ShootPlayerVehicleType == VehicleTypes.LightVehicle
									or p_Bot._ShootPlayerVehicleType == VehicleTypes.AMTRAC
									or p_Bot._ShootPlayerVehicleType == VehicleTypes.LightAA
									or p_Bot._ShootPlayerVehicleType == VehicleTypes.NoArmorVehicle
									or p_Bot._ShootPlayerVehicleType == VehicleTypes.MavBot)
							then
								p_Bot._VehicleWeaponSlotToUse = 2
							else
								p_Bot._VehicleWeaponSlotToUse = 1
							end
						elseif m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.ScoutChopper) then
							if p_Bot.m_Player.controlledEntryId == 0
								and m_Vehicles:IsAirVehicleType(p_Bot._ShootPlayerVehicleType)
							then
								p_Bot._VehicleWeaponSlotToUse = 1
							else
								p_Bot._VehicleWeaponSlotToUse = 2
							end
						elseif m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.IFV) then
							if p_Bot.m_Player.controlledEntryId == 0 and
								(p_Bot._ShootPlayerVehicleType == VehicleTypes.Tank
									or p_Bot._ShootPlayerVehicleType == VehicleTypes.MobileArtillery
									or p_Bot._ShootPlayerVehicleType == VehicleTypes.AMTRAC
									or p_Bot._ShootPlayerVehicleType == VehicleTypes.AntiAir
									or p_Bot._ShootPlayerVehicleType == VehicleTypes.IFV)
							then
								if p_Bot._VehicleSecondaryWeaponTimer == 0 then
									p_Bot._VehicleSecondaryWeaponTimer = 12.0
								end

								if p_Bot._VehicleSecondaryWeaponTimer >= 8.0 then
									p_Bot._VehicleWeaponSlotToUse = 2
								else
									p_Bot._VehicleWeaponSlotToUse = 1
								end
							else
								p_Bot._VehicleWeaponSlotToUse = 1
							end
						elseif m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.Plane) then
							p_Bot._VehicleWeaponSlotToUse = 1
						else
							p_Bot._VehicleWeaponSlotToUse = 1
						end
					else
						p_Bot._VehicleWeaponSlotToUse = 1 -- Primary.
					end
				else
					p_Bot._ShootModeTimer = 0.0 -- End attack.
				end
			else                 -- Infantery Soldier.
				if s_WeaponSlots > 1 then
					-- If in Tank and target == soldier and distance small enough → LMG / HMG
					if m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.Tank) and
						p_Bot._DistanceToPlayer < Config.MaxShootDistance then
						p_Bot._VehicleWeaponSlotToUse = 2
					else
						p_Bot._VehicleWeaponSlotToUse = 1
					end
					-- To-do more vehicles and more logic.
				else
					p_Bot._VehicleWeaponSlotToUse = 1 -- Primary.
				end
			end


			-- Shooting sequence.
			if p_Bot.m_ActiveWeapon ~= nil then
				if m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.AntiAir) then
					if p_Bot._ShotTimer >= 5.0 then
						p_Bot._ShotTimer = 0.0
					end
					if p_Bot._ShotTimer >= 0.5 and p_Bot._VehicleReadyToShoot then
						self:Fire(p_Bot)
					end
				elseif m_Vehicles:IsVehicleType(p_Bot.m_ActiveVehicle, VehicleTypes.Plane) then
					-- Jets fire in VehicleJetControl:UpdateYawJet, every fast update while on target. No bursts.
				else
					if p_Bot._ShotTimer >= (0.6 * p_Bot._FireCycleModifier) then
						p_Bot._ShotTimer = 0.0
						p_Bot._FireCycleModifier = 0.8 + (math.random() * 1.2) -- between 0.8 and 2.0
					end
					if p_Bot._ShotTimer >= (0.3 * p_Bot._FireCycleModifier) and p_Bot._VehicleReadyToShoot then
						self:Fire(p_Bot)
					end
				end
				p_Bot._ShotTimer = p_Bot._ShotTimer + p_DeltaTime
				p_Bot._SoundTimer = p_Bot._SoundTimer + p_DeltaTime
			end
		else
			p_Bot._TargetPitch = 0.0
			p_Bot._VehicleWeaponSlotToUse = 1 -- Primary.
			p_Bot:AbortAttack()
			p_Bot:_ResetActionFlag(BotActionFlags.C4Active)
			p_Bot:_ResetActionFlag(BotActionFlags.GrenadeActive)
		end
	else -- Reset if enemy is dead or shooting is disabled.
		p_Bot:AbortAttack()
	end

	p_Bot._VehicleSecondaryWeaponTimer = math.max(p_Bot._VehicleSecondaryWeaponTimer - p_DeltaTime, 0)
end

local MATE_BLAST = 7.0    -- metres round the target a shell or an autocannon burst hurts
local MATE_LANE = 1.5     -- metres beside the line of fire
local MATE_NEAR = 4.0     -- metres from the vehicle's origin: beside its own hull, under the gun
local MATE_CHECK = 0.3    -- seconds one answer holds

---Does a soldier of the crew's own team stand on foot next to the target, or in the line of fire? One burst at an enemy in
---a melee cost seven of the gunner's own men.
---@param p_Bot Bot
---@return boolean
function VehicleAttacking:IsMateInFire(p_Bot)
	local s_Now = m_Utilities:GetTime()
	if p_Bot._VehicleMateAt ~= nil and s_Now >= p_Bot._VehicleMateAt and s_Now - p_Bot._VehicleMateAt < MATE_CHECK then return p_Bot._VehicleMate end
	local s_Vehicle, s_Enemy = p_Bot.m_Player.controlledControllable, p_Bot._ShootPlayer
	if s_Vehicle == nil or s_Enemy == nil or s_Enemy.soldier == nil then return false end
	local s_From, s_Target = s_Vehicle.transform.trans, m_Utilities:GetSeatedPosition(s_Enemy)
	local s_X, s_Y, s_Z = s_Target.x - s_From.x, s_Target.y - s_From.y, s_Target.z - s_From.z
	local s_Length = math.max(0.01, math.sqrt(s_X * s_X + s_Z * s_Z))
	p_Bot._VehicleMateAt, p_Bot._VehicleMate = s_Now, false
	for _, l_Player in pairs(PlayerManager:GetPlayersByTeam(p_Bot.m_Player.teamId)) do
		if l_Player ~= p_Bot.m_Player and l_Player.soldier ~= nil and l_Player.attachedControllable == nil then
			local s_Pos = l_Player.soldier.worldTransform.trans
			local s_Dx, s_Dz = s_Pos.x - s_From.x, s_Pos.z - s_From.z
			local s_Along = (s_Dx * s_X + s_Dz * s_Z) / s_Length
			if (s_Dx - s_X) ^ 2 + (s_Dz - s_Z) ^ 2 < MATE_BLAST ^ 2 and math.abs(s_Pos.y - s_Target.y) < 4.0
				or s_Along > MATE_NEAR and s_Along < s_Length and math.abs(s_Dx * s_Z - s_Dz * s_X) / s_Length < MATE_LANE
				and math.abs(s_Pos.y - s_From.y - s_Y * s_Along / s_Length) < 2.5 then
				p_Bot._VehicleMate = true
				break
			end
		end
	end
	return p_Bot._VehicleMate
end

function VehicleAttacking:Fire(p_Bot)
	if m_Vehicles:IsNotVehicleTerrain(p_Bot.m_ActiveVehicle, VehicleTerrains.Air) and self:IsMateInFire(p_Bot) then return end
	p_Bot._VehicleShots = (p_Bot._VehicleShots or 0) + 1 -- updates on the trigger, for the log (BotCommands:_AtCensus)
	p_Bot._SoundTimer = 0.0
	p_Bot:_SetInput(EntryInputActionEnum.EIAFire, 1)
end

---@param p_Bot Bot
function VehicleAttacking:UpdateAttackStationaryAAVehicle(p_Bot)
	if p_Bot._VehicleReadyToShoot then
		p_Bot:_SetInput(EntryInputActionEnum.EIAFire, 1)
	end
end

if g_VehicleAttacking == nil then
	---@type VehicleAttacking
	g_VehicleAttacking = VehicleAttacking()
end

return g_VehicleAttacking
