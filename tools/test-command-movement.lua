-- Run with vu-devenv tools/lua54 from this checkout. Exercise the real command and movement updates.
local HERE = arg and arg[0] and arg[0]:match('^(.*)/tools/[^/]+$') or '.'
local now, blocked = 0, 0
function class() local c = {}; c.__index = c; return c end
Logger = function() return { Write = function() end } end
Events = { Dispatch = function() end }
BotActionFlags = { MeleeActive=1 }
BotMoveSpeeds = { NoMovement = 0, SlowCrouch = 2, Normal = 3, Sprint = 4, Slow = 1 }
NavZoneFlags = { Jump = 1, Crouch = 2 }
EntryInputActionEnum = { EIAJump = 1, EIAQuicktimeJumpClimb = 2 }
Debug, Registry, Config = { Server = {} }, { BOT = { TARGET_DISTANCE_WAYPOINT = 0.8, TARGET_HEIGHT_DISTANCE_WAYPOINT = 1.5 } }, { OverWriteBotSpeedMode = 0 }
function Vec3(x,y,z)
	return { x=x, y=y, z=z, Distance=function(a,b) return math.sqrt((a.x-b.x)^2+(a.y-b.y)^2+(a.z-b.z)^2) end }
end
PhysicsEntity = function() return {velocity=Vec3(0,0,0)} end
local mesh = { Points = {{X=0,Y=0,Z=0},{X=20,Y=0,Z=0,Clearance=1}}, Part={1,1} }
local nav = {
	GetMesh = function() return mesh end,
	Route = function() return {1,2} end,
	Positions = function() return {
		{Position=Vec3(4,0,0), Flags=NavZoneFlags.Jump, Narrow='1:2'},
		{Position=Vec3(20,0,0), Flags=NavZoneFlags.Crouch, Point=2},
	} end,
	BlockEdge = function(_,m,a,b) assert(m==mesh and a==1 and b==2); blocked=blocked+1 end,
}
package.loaded.NavZones = nav
package.loaded['__shared/Utilities'] = { GetTime=function() return now end }
for _,name in ipairs({'BotManager','Vehicles','PluginManager','NavRoutes','NodeCollection','PathSwitcher','Debug/DebugBridge'}) do
	package.loaded[name] = {}
end
Bot, g_BotCommands = class(), {}
package.loaded.VehicleCommands = setmetatable({}, { __index = function() return function() end end })
dofile(HERE .. '/ext/Server/BotCommands.lua')
dofile(HERE .. '/ext/Server/Bot/BotZoneMovement.lua')
dofile(HERE .. '/ext/Server/Bot/BotMovement.lua')
local executor = setmetatable({m_VehicleCheckFailed=true,m_NextUpdate=0,m_Commands={}}, BotCommands)
local transform = {trans=Vec3(0,0,0)}
local inputs = {}
local bot = setmetatable({
	m_Player={id=1,soldier={worldTransform=transform}},
	_RemoteWalk={CommandId='cmd1',ManagedRoute=true},
	_ResetActionFlag=function() end,
	_ApplyReactionAction=function() end, _HandleSidwardsMovement=function() end,
	_SetInput=function(_,key,v) inputs[key]=v end,
	_ObstacleSequenceTimer=0, _StuckTimer=0,
	_DetectObstacle=function() return false end, _CrowdHandling=function() return false end,
},Bot)
local points, goal = executor:RouteBot(bot,Vec3(20,0,0))
assert(points and points[1].Narrow and points[2].Clearance==1 and points[2].SpeedMode==BotMoveSpeeds.SlowCrouch)
bot._FollowWayPoints=points
transform.trans=Vec3(2.7,0,0)
bot:UpdateNormalMovement(0.1)
assert(bot.m_ActiveSpeedValue==BotMoveSpeeds.Normal and inputs[1]==1 and inputs[2]==1, 'narrow jump ignored')
-- Exhaust the actual obstacle sequence at this corner with teleporting enabled.
Config.TeleportIfStuck=true
bot._ObstacleSequenceTimer, bot._ObstacleRetryCounter, bot._ObstacleStartDistance=2.7,1,1.3
bot:UpdateNormalMovement(0.1)
assert(#points==3 and bot._ObstacleRetryCounter==0, 'obstacle skip consumed a mesh connection')
bot.m_Input={authoritativeAimingYaw=math.pi/2}
bot:UpdateNormalMovement(0.1)
assert(bot.m_ActiveSpeedValue==BotMoveSpeeds.Slow, 'sprinting away from a corner')
-- A turn beside a wall can put the bot on the outgoing side of the waypoint plane.
-- Only a pass close to the actual corner is allowed to advance the route.
bot.m_YawOffset, bot._ObstacleSequenceTimer, bot._LastWayDistance=0,0,1
transform.trans=Vec3(8,0,3)
bot:UpdateTargetMovement()
assert(bot._TargetPoint==points[1], 'cut across a distant mesh corner')
transform.trans=Vec3(4.1,0,0)
bot:UpdateTargetMovement()
assert(bot._TargetPoint==points[2], 'missed a genuine corner pass')
-- a teammate in the way (bots jammed in a corridor): wait, no penalty on the connection, no way round
local mates = {bot.m_Player, {soldier={worldTransform={trans=Vec3(1.2,0,0)}}}}
PlayerManager = {GetPlayersByTeam=function() return mates end}
local queued={Bot=bot,End=goal,AnchorTime=0,Reroutes=0}
executor.m_Commands[1]={Bots={queued},Started=0}
transform.trans=Vec3(0,0,0)
for i=0,30 do now=i; executor:OnBotManagerPreUpdate(0.25) end
assert(blocked==0 and queued.Reroutes==0 and queued.Crowd==3, 'a crowd taken for a blocked connection')
mates[2]=nil
now, executor.m_NextUpdate = 0, 0
local entry={Bot=bot,End=goal,AnchorTime=0,Reroutes=0}
executor.m_Commands[1]={Bots={entry},Started=0}
for i=0,9 do
	now=i
	transform.trans=Vec3(0,0,(-1)^i)
	executor:OnBotManagerPreUpdate(0.25)
end
assert(blocked==1 and entry.Reroutes==1, 'sideways oscillation kept a blocked edge alive')
assert(bot._FollowWayPoints~=points and bot._RemoteWalk.ManagedRoute)
-- arrived: 3 m from the end, or as near as the command asks
local close={Bot=bot,End=goal,AnchorTime=20,Reroutes=0,Near=1.5}
executor.m_Commands={[2]={Bots={close},Started=20}}
bot._RemoteWalk={CommandId='cmd2',ManagedRoute=true}
bot._FollowWayPoints={{Position=goal}}
now=20; transform.trans=Vec3(17.5,0,0); executor:OnBotManagerPreUpdate(0.25)
assert(not close.Arrived, 'stopped 2.5 m short of a point it has to get to')
now=21; transform.trans=Vec3(18.8,0,0); executor:OnBotManagerPreUpdate(0.25)
assert(close.Arrived)
print('PASS: Commander mesh approach, obstacle ownership and reroute on oscillation')
