-- lua tools/test-text-feeds.lua: the feeds for other mods go out as one JSON text, with the same content as before.
local s_Fail = 0
local function check(p_Ok, p_Text) print((p_Ok and 'ok   ' or 'FAIL ') .. p_Text) if not p_Ok then s_Fail = s_Fail + 1 end end

-- the game's json.encode refuses NaN, like here
json = {}
function json.encode(p_Value)
	if type(p_Value) == 'number' then assert(p_Value == p_Value and math.abs(p_Value) ~= math.huge, 'not a JSON number') return tostring(p_Value) end
	if type(p_Value) == 'string' then return '"' .. p_Value .. '"' end
	if type(p_Value) ~= 'table' then return tostring(p_Value) end
	local s_Parts = {}
	if #p_Value > 0 then
		for _, l_Value in ipairs(p_Value) do s_Parts[#s_Parts + 1] = json.encode(l_Value) end
		return '[' .. table.concat(s_Parts, ',') .. ']'
	end
	for l_Key, l_Value in pairs(p_Value) do s_Parts[#s_Parts + 1] = '"' .. l_Key .. '":' .. json.encode(l_Value) end
	table.sort(s_Parts)
	return '{' .. table.concat(s_Parts, ',') .. '}'
end

local s_Handlers, s_Sent = {}, {}
Events = {}
function Events:Subscribe(p_Name, p_Self, p_Function) s_Handlers[p_Name] = s_Handlers[p_Name] or {} table.insert(s_Handlers[p_Name], function(...) p_Function(p_Self, ...) end) end
function Events:Dispatch(p_Name, ...) s_Sent[#s_Sent + 1] = { p_Name, ... } end
local function fire(p_Name, ...) for _, l_Handler in ipairs(s_Handlers[p_Name]) do l_Handler(...) end end
function class() local s_Class = {} s_Class.__index = s_Class return setmetatable(s_Class, { __call = function() local s_New = setmetatable({}, s_Class) s_New:__init() return s_New end }) end

local s_Velocity = { x = 3, y = 0, z = 4 }
PhysicsEntity = function() return { velocity = s_Velocity } end
local function bot(p_Id, p_Target) return { m_Player = { id = p_Id, soldier = {} }, _ShootPlayer = p_Target and { id = p_Target } or nil, _StuckTimer = 0, m_Suppression = 0,
	_TargetPoint = { Position = { x = 1.26, y = 2, z = 3 }, SpeedMode = 3 }, _RemoteWalk = { CommandId = 'cmd7' }, _FollowWayPoints = { { Position = { x = 1, y = 2, z = 3 } } } } end
local s_Bots = { bot(5, 9), bot(6), bot(7) }
package.loaded['BotManager'] = { GetBots = function() return s_Bots end }
dofile('ext/Server/BotDebugPublisher.lua')
dofile('ext/Server/BotStatePublisher.lua')
local function tick(p_Name) s_Sent = {} fire('Engine:Update', 1.0) for _, l_Event in ipairs(s_Sent) do if l_Event[1] == p_Name then return l_Event[2] end end end

fire('FunBots:DebugMode', false, true)
local s_Text = tick('FunBots:BotDebug')
check(type(s_Text) == 'string', 'targets go out as one text')
check(s_Text == '[{"c":"","p":5,"s":9}]', 'only the bot that shoots is in it: ' .. tostring(s_Text))
s_Bots[1]._ShootPlayer = nil
check(tick('FunBots:BotDebug') == '[]', 'nobody shoots any more: an empty list, so the receiver forgets the old targets')
fire('FunBots:DebugMode', true, true)
s_Text = tick('FunBots:BotDebug')
local _, s_Count = s_Text:gsub('"p":', '')
check(s_Count == 3 and s_Text:find('"c":"cmd7"', 1, true) and s_Text:find('"w":[1.0,2.0,3.0]', 1, true), 'with routes every bot is in it, with command and route')

fire('FunBots:BotStateMode', 1.0)
s_Text = tick('FunBots:BotState')
check(type(s_Text) == 'string' and s_Text:find('"v":5.0', 1, true) and s_Text:find('"mv":"command"', 1, true), 'the state goes out as one text')
s_Velocity = { x = 0 / 0, y = 0, z = 1 / 0 }
s_Bots[1]._TargetPoint.Position.x = 0 / 0
local s_Ok, s_Result = pcall(tick, 'FunBots:BotState')
check(s_Ok and type(s_Result) == 'string', 'a bot with a broken speed does not stop the feed')
s_Bots = {}
check(tick('FunBots:BotState') == nil and tick('FunBots:BotDebug') == nil, 'nothing is sent without living bots (a map may be loading)')
print(s_Fail == 0 and 'all passed' or s_Fail .. ' failed')
os.exit(s_Fail == 0 and 0 or 1)
