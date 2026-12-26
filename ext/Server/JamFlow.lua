---@class JamFlow
---@overload fun():JamFlow
JamFlow = class('JamFlow')

-- One direction at a time through a jammed narrow passage. Two streams of soldiers that meet on a gangway or a staircase
-- one or two soldiers wide lock for good: on XP1_001 thirty bots of seven squads stood on a 20 m gangway, some for forty
-- minutes, because the way over it and the way round it cost nearly the same and every bot chose for itself.
-- BotCommands reports a bot that stands behind another one there. The direction most of the bots there want counts for
-- FLOW_SECONDS: routes against it cost AGAINST_COST a connection (who is in it turns round, who comes takes the other
-- way), and a bot that only stands there steps out.

local FLOW_CLEARANCE = 1.25  -- metres from a point to the next wall: narrower passages have one direction in a jam
local FLOW_REACH = 25.0      -- metres of the passage each way from the bot that reported it
local FLOW_SECONDS = 60.0
local AGAINST_COST = 300.0
local OUT_ROOM = 2.0         -- metres to the next wall: here a bot has stepped out

function JamFlow:__init()
	self:OnLevelDestroy()
end

function JamFlow:OnLevelDestroy()
	self.m_Flows = {}
	self.m_Costs = nil
end

local function _Tight(p_Mesh, p_Index)
	return (p_Mesh.Points[p_Index].Clearance or 99.0) < FLOW_CLEARANCE
end

---Metres along the passage from p_Start to its points and to the first ones outside it.
local function _Walk(p_Mesh, p_Start)
	local s_Distances, s_Open = { [p_Start] = 0.0 }, { p_Start }
	while #s_Open > 0 do
		local s_Next = {}
		for _, l_From in ipairs(s_Open) do
			if _Tight(p_Mesh, l_From) or l_From == p_Start then
				for _, l_Edge in ipairs(p_Mesh.Neighbours[l_From]) do
					local s_Distance = s_Distances[l_From] + math.max(0.1, l_Edge.Cost)
					if not l_Edge.Removed and s_Distance <= FLOW_REACH and s_Distance < (s_Distances[l_Edge.To] or math.huge) then
						s_Distances[l_Edge.To] = s_Distance
						s_Next[#s_Next + 1] = l_Edge.To
					end
				end
			end
		end
		s_Open = s_Next
	end
	return s_Distances
end

---How far along the passage each point is, seen from someone who goes from p_From to p_To.
local function _Along(p_Mesh, p_From, p_To)
	local s_FromStart, s_FromEnd = _Walk(p_Mesh, p_From), _Walk(p_Mesh, p_To)
	local s_Along = {}
	for l_Index, l_Distance in pairs(s_FromStart) do
		local s_Other = s_FromEnd[l_Index]
		if s_Other ~= nil then s_Along[l_Index] = l_Distance > s_Other and l_Distance or -s_Other end
	end
	return s_Along
end

---+1 with the flow, -1 against it, 0 not in it.
local function _Side(p_Flow, p_WayPoint)
	local s_From = p_WayPoint ~= nil and p_WayPoint.EdgeFrom ~= nil and p_Flow.Along[p_WayPoint.EdgeFrom] or nil
	local s_To = p_WayPoint ~= nil and p_WayPoint.EdgeTo ~= nil and p_Flow.Along[p_WayPoint.EdgeTo] or nil
	if s_From == nil or s_To == nil or math.abs(s_To - s_From) < 0.05 then return 0 end
	return s_To > s_From and 1 or -1
end

function JamFlow:_Expire(p_Mesh, p_Now)
	for l_Index = #self.m_Flows, 1, -1 do
		local s_Flow = self.m_Flows[l_Index]
		if s_Flow.Mesh ~= p_Mesh or p_Now >= s_Flow.Until or p_Now < s_Flow.Until - FLOW_SECONDS then
			table.remove(self.m_Flows, l_Index)
			self.m_Costs = nil
		end
	end
end

---A bot stands behind another one on its way to p_WayPoint. Makes the passage one-way unless it is already.
---@param p_Bots Bot[] who may be in it
---@return string|nil what was decided, for the log
function JamFlow:Report(p_Mesh, p_WayPoint, p_Bots, p_Now)
	self:_Expire(p_Mesh, p_Now)
	local s_From, s_To = p_WayPoint.EdgeFrom, p_WayPoint.EdgeTo
	if s_From == nil or s_To == nil or s_From == s_To or p_Mesh.Points[s_From] == nil or p_Mesh.Points[s_To] == nil then return nil end
	if not _Tight(p_Mesh, s_From) and not _Tight(p_Mesh, s_To) then return nil end
	for _, l_Flow in ipairs(self.m_Flows) do
		if l_Flow.Along[s_From] ~= nil and l_Flow.Along[s_To] ~= nil then return nil end
	end
	local s_Flow = { Mesh = p_Mesh, Along = _Along(p_Mesh, s_From, s_To), Until = p_Now + FLOW_SECONDS }
	local s_With, s_Against = 0, 0
	for _, l_Bot in ipairs(p_Bots) do
		local s_Side = l_Bot.m_Player ~= nil and l_Bot.m_Player.soldier ~= nil and _Side(s_Flow, (l_Bot._FollowWayPoints or {})[1]) or 0
		if s_Side > 0 then s_With = s_With + 1 elseif s_Side < 0 then s_Against = s_Against + 1 end
	end
	if s_Against > s_With then
		for l_Index, l_Along in pairs(s_Flow.Along) do s_Flow.Along[l_Index] = -l_Along end
		s_With, s_Against = s_Against, s_With
	end
	self.m_Flows[#self.m_Flows + 1] = s_Flow
	self.m_Costs = nil
	return string.format('%d bots one way, %d the other', s_With, s_Against)
end

---Metres added per connection against a flow, for NavZones:Route: from -> to -> metres. nil without a jam.
function JamFlow:Costs(p_Mesh, p_Now)
	self:_Expire(p_Mesh, p_Now)
	if #self.m_Flows == 0 then return nil end
	if self.m_Costs == nil then
		self.m_Costs = {}
		for _, l_Flow in ipairs(self.m_Flows) do
			for l_From, l_Along in pairs(l_Flow.Along) do
				for _, l_Edge in ipairs(p_Mesh.Neighbours[l_From]) do
					local s_To = l_Flow.Along[l_Edge.To]
					if s_To ~= nil and s_To < l_Along - 0.05 and (_Tight(p_Mesh, l_From) or _Tight(p_Mesh, l_Edge.To)) then
						self.m_Costs[l_From] = self.m_Costs[l_From] or {}
						self.m_Costs[l_From][l_Edge.To] = AGAINST_COST
					end
				end
			end
		end
	end
	return self.m_Costs
end

---Is the bot on its way to p_WayPoint against the flow?
function JamFlow:IsAgainst(p_Mesh, p_WayPoint, p_Now)
	self:_Expire(p_Mesh, p_Now)
	for _, l_Flow in ipairs(self.m_Flows) do
		if _Side(l_Flow, p_WayPoint) < 0 then return true end
	end
	return false
end

---The points a bot at p_Point walks to get out of the passage with the flow; nil: it does not stand in one.
---@return integer[]|nil
function JamFlow:WayOut(p_Mesh, p_Point, p_Now)
	self:_Expire(p_Mesh, p_Now)
	if not _Tight(p_Mesh, p_Point) then return nil end
	for _, l_Flow in ipairs(self.m_Flows) do
		local s_Here = l_Flow.Along[p_Point]
		if s_Here ~= nil then
			local s_Came, s_Open = { [p_Point] = p_Point }, { p_Point }
			local s_Index = 1
			while s_Index <= #s_Open do
				local s_Current = s_Open[s_Index]
				s_Index = s_Index + 1
				if (p_Mesh.Points[s_Current].Clearance or 99.0) >= OUT_ROOM then
					local s_Route = {}
					while s_Current ~= p_Point do
						table.insert(s_Route, 1, s_Current)
						s_Current = s_Came[s_Current]
					end
					return s_Route
				end
				for _, l_Edge in ipairs(p_Mesh.Neighbours[s_Current]) do
					local s_To = l_Edge.To
					local s_Along = l_Flow.Along[s_To]
					if not l_Edge.Removed and s_Came[s_To] == nil and (s_Along ~= nil and s_Along > s_Here
						or s_Along == nil and (l_Flow.Along[s_Current] or 0.0) > s_Here) then
						s_Came[s_To] = s_Current
						if #s_Open < 200 then s_Open[#s_Open + 1] = s_To end
					end
				end
			end
		end
	end
	return nil
end

return JamFlow()
