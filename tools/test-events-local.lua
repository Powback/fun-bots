-- fun-bots' own events must stay in fun-bots: an event to all mods waits for each of them.
-- An event that this mod subscribes to itself is its own, except the FunBots:* ones (the API for other mods).
--   lua tools/test-events-local.lua
local function read(p_File) local s_File = assert(io.open(p_File)); local s_Text = s_File:read('a'); s_File:close(); return s_Text end
local s_Files, s_Own = {}, {}
for l_File in io.popen('find ext/Server ext/Shared -name "*.lua"'):lines() do s_Files[l_File] = read(l_File) end
for _, l_Text in pairs(s_Files) do
	for l_Name in l_Text:gmatch('%f[%w]Events:Subscribe%(%s*[\'"]([^\'"]+)') do s_Own[l_Name] = true end
end
assert(s_Own['Bot:AbortWait'], 'found the subscriptions')
local s_Bad = {}
for l_File, l_Text in pairs(s_Files) do
	for l_Name in l_Text:gmatch('%f[%w]Events:Dispatch%(%s*[\'"]([^\'"]+)') do
		if s_Own[l_Name] and not l_Name:find('^FunBots:') then s_Bad[#s_Bad + 1] = l_File .. ': ' .. l_Name end
	end
end
assert(#s_Bad == 0, 'Events:DispatchLocal for these:\n' .. table.concat(s_Bad, '\n'))
print('PASS events-local')
