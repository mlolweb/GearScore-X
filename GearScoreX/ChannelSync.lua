-------------------------------------------------------------------------------
-- GearScoreX — ChannelSync.lua
-- Hidden realm channel GSXv1. Same-zone score updates only.
-------------------------------------------------------------------------------

local GSX = GearScoreX or {}
GearScoreX = GSX

local CHANNEL_NAME = "GSXv1"
local PREFIX = "GSX1"
local CMD_UPDATE = "UPD"
local SEND_GAP = 1.0
local JOIN_RETRY_MIN = 1.5
local JOIN_RETRY_MAX = 10
local HIDE_AGAIN = 5
local ZONE_POLL = 1
local FUTURE_SKEW = 30
local DUMP_CAP = 8
local MAX_PACKET = 220
local REPLY_WAIT = 8
local ANSWER_CAP = 3
local WAVE_TTL = 8
local PRIORITY_DELAY = 3
local REFRESH_INTERVAL = 75
local PULSE_LINE_CAP = 3
local PEER_SILENCE = 60
local REDISCOVER_MIN = 60
local REDISCOVER_MAX = 120
local H_SUPPRESS = 20
local CHAT_HOLD = 10
local R_DELAY = 0.25
local R_COOLDOWN = 30
local R_GAP = 2
local R_REPLY_WAIT = 4
local MAX_GS = 100000
local MAX_ILVL = 400
local MAX_RES = 20000
local MAX_NAME_BYTES = 48

local CHANNEL_EVENTS = {
	"CHAT_MSG_CHANNEL",
	"CHAT_MSG_CHANNEL_NOTICE",
	"ZONE_CHANGED",
	"ZONE_CHANGED_INDOORS",
	"ZONE_CHANGED_NEW_AREA",
	"PLAYER_ENTERING_WORLD",
	"PLAYER_LOGOUT",
}

local frame = CreateFrame("Frame")
local running = false
local filterInstalled = false
local channelId = nil
local zoneRaw = nil
local zoneKey = nil
local joinElapsed = 0
local joinWait = JOIN_RETRY_MIN
local hideElapsed = 0
local zoneElapsed = 0
local lastSendAt = 0
local rawQueue = {}
local replyAt = nil
local lastReplyAt = 0
local waveUntil = 0
local answersHeard = 0
local sentAnswers = 0
local seenWave = {}
local lastNotedKey = nil
local lastNotedAt = 0
local dumpRows = {}
local dumpHeader = nil
local dumpMode = nil
local lastRefreshAt = 0
local pulseLinesSent = 0
local lastPulseShared = {}
local lastPeerAt = 0
local listenStartedAt = 0
local pulsePaused = false
local nextDiscoverAt = 0
local lastHAt = 0
local lastPlayerChatAt = 0
local chatHookInstalled = false
local dirtyLocal = {}
local priorityAt = nil
local pendingR = {}
local lastRGuidAt = {}
local lastRSendAt = 0
local targetReplyAt = nil
local targetReplyGuid = nil
local lastTargetReplyAt = 0
local clearDump

local GetTime = GetTime
local UnitName = UnitName
local string_format = string.format
local string_find = string.find
local string_sub = string.sub
local string_match = string.match
local string_lower = string.lower
local string_upper = string.upper
local string_gsub = string.gsub
local string_gmatch = string.gmatch
local tinsert = tinsert
local tremove = tremove
local math_floor = math.floor
local math_random = math.random

local function trim(text)
	if type(text) ~= "string" then
		return nil
	end
	text = string_gsub(text, "^%s*(.-)%s*$", "%1")
	if text == "" then
		return nil
	end
	return text
end

local function stripEscapes(text)
	if type(text) ~= "string" then
		return text
	end
	text = string_gsub(text, "|c%x%x%x%x%x%x%x%x", "")
	text = string_gsub(text, "|r", "")
	text = string_gsub(text, "|H.-|h(.-)|h", "%1")
	text = string_gsub(text, "|T.-|t", "")
	text = string_gsub(text, "|n", "")
	text = string_gsub(text, "[\r\n]", "")
	return text
end

local function extractPayload(msg)
	if type(msg) ~= "string" then
		return nil
	end
	msg = stripEscapes(msg)
	local hashAt = string_find(msg, PREFIX .. "#", 1, true)
	local pipeAt = string_find(msg, PREFIX .. "|", 1, true)
	local at = hashAt
	if not at or (pipeAt and pipeAt < at) then
		at = pipeAt
	end
	if not at then
		return nil
	end
	msg = string_sub(msg, at)
	if string_sub(msg, 1, #PREFIX + 1) == (PREFIX .. "#") then
		msg = (string_gsub(msg, "#", "|"))
	end
	return msg
end

local function normZone(text)
	text = trim(text)
	if not text then
		return nil
	end
	return string_lower(text)
end

local function unixNow()
	if type(time) ~= "function" then
		return nil
	end
	return time()
end

local function normGuid(guid)
	if GSX.NormGuid then
		return GSX.NormGuid(guid)
	end
	if type(guid) ~= "string" then
		return nil
	end
	return guid
end

local function refreshZone()
	if type(GetRealZoneText) ~= "function" then
		zoneRaw = nil
		zoneKey = nil
		return
	end
	local text = trim(GetRealZoneText())
	if text then
		text = trim(stripEscapes(text))
	end
	if not text or string_find(text, "|", 1, true) or string_find(text, "#", 1, true) then
		zoneRaw = nil
		zoneKey = nil
		return
	end
	zoneRaw = text
	zoneKey = string_lower(text)
	if GSX.TagUntaggedLocalScores then
		GSX.TagUntaggedLocalScores(zoneKey)
	end
end

local function hideChannel()
	local windows = NUM_CHAT_WINDOWS or 10
	if windows < 10 then
		windows = 10
	end
	for i = 1, windows do
		if RemoveChatWindowChannel then
			pcall(RemoveChatWindowChannel, i, CHANNEL_NAME)
		end
		local chat = _G["ChatFrame" .. i]
		if chat and ChatFrame_RemoveChannel then
			pcall(ChatFrame_RemoveChannel, chat, CHANNEL_NAME)
		end
	end
end

local function namedChannel(name)
	if type(GetChannelName) ~= "function" then
		return nil
	end
	local a, b = GetChannelName(name)
	if type(a) == "number" and a > 0 then
		return a
	end
	if type(b) == "number" and b > 0 then
		return b
	end
	return nil
end

local function otherChannelReady()
	if type(GetChannelList) == "function" then
		local list = { GetChannelList() }
		local i = 1
		while i <= #list do
			local a, b = list[i], list[i + 1]
			local id, name
			if type(a) == "number" then
				id, name = a, b
				i = i + 3
			elseif type(b) == "number" then
				id, name = b, a
				i = i + 3
			else
				i = i + 1
			end
			if type(id) == "number" and id > 0 and type(name) == "string" and name ~= CHANNEL_NAME then
				return true
			end
		end
	end
	return namedChannel("General") or namedChannel("Trade") or namedChannel("LocalDefense")
end

-- City channels take the low numbers. Joining before them makes GSXv1 channel 1.
local function joinAllowed()
	return otherChannelReady()
end

local function isSyncChannel(channelString, channelName)
	if channelName == CHANNEL_NAME or channelString == CHANNEL_NAME then
		return true
	end
	if type(channelString) ~= "string" then
		return false
	end
	local suffix = " " .. CHANNEL_NAME
	if string_sub(channelString, -#suffix) == suffix then
		return true
	end
	suffix = "." .. CHANNEL_NAME
	return string_sub(channelString, -#suffix) == suffix
end

local function suppressChannelMessage(msg, channelString, channelName)
	if isSyncChannel(channelString, channelName) then
		return true
	end
	if type(msg) ~= "string" then
		return false
	end
	return extractPayload(msg) ~= nil
end

local function readFilterArgs(...)
	local a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11 = ...
	if type(a2) == "string" and string_sub(a2, 1, 8) == "CHAT_MSG" then
		return a3, a4, a6, a11
	end
	return a1, a2, a4, a9
end

local function installFilter()
	if filterInstalled or type(ChatFrame_AddMessageEventFilter) ~= "function" then
		return
	end
	filterInstalled = true
	ChatFrame_AddMessageEventFilter("CHAT_MSG_CHANNEL", function(...)
		local msg, _, channelString, channelName = readFilterArgs(...)
		if suppressChannelMessage(msg, channelString, channelName) then
			return true
		end
	end)
end

local function readChannelId()
	if type(GetChannelName) ~= "function" then
		return nil
	end
	local a, b = GetChannelName(CHANNEL_NAME)
	if type(a) == "number" and a > 0 then
		return a
	end
	if type(b) == "number" and b > 0 then
		return b
	end
	return nil
end

local function settleChannel()
	local id = readChannelId()
	if not id then
		return
	end
	channelId = id
	hideChannel()
end

local function joinChannel()
	if channelId and readChannelId() then
		return
	end
	if not joinAllowed() then
		return
	end
	if JoinTemporaryChannel then
		pcall(JoinTemporaryChannel, CHANNEL_NAME)
	end
	if not readChannelId() and JoinChannelByName then
		pcall(JoinChannelByName, CHANNEL_NAME)
	end
	if not readChannelId() then
		channelId = nil
		joinWait = joinWait * 1.5
		if joinWait > JOIN_RETRY_MAX then
			joinWait = JOIN_RETRY_MAX
		end
		return
	end
	joinWait = JOIN_RETRY_MIN
	settleChannel()
end

local function isSelf(sender)
	if type(sender) ~= "string" then
		return false
	end
	local mine = UnitName("player")
	if type(mine) ~= "string" or mine == "" then
		return false
	end
	local short = string_match(sender, "^([^%-]+)") or sender
	return short == mine
end

local function validName(name)
	if type(name) ~= "string" then
		return false
	end
	local n = #name
	if n < 2 or n > MAX_NAME_BYTES then
		return false
	end
	if string_find(name, "[%c%s:;|#]") then
		return false
	end
	return true
end

local function parseInt(text, minValue, maxValue)
	if type(text) ~= "string" or not string_match(text, "^%-?%d+$") then
		return nil
	end
	local value = tonumber(text)
	if not value or value < minValue or value > maxValue then
		return nil
	end
	return value
end

local function acceptableStamp(stamp)
	local nowStamp = unixNow()
	if not nowStamp then
		return true
	end
	local age = nowStamp - stamp
	if age < -FUTURE_SKEW then
		return -age > 86400
	end
	local maxAge = GSX.CACHE_TTL or 300
	if age > maxAge and age <= 86400 then
		return false
	end
	return true
end

local function stampAge(stamp)
	local nowStamp = unixNow()
	if not nowStamp or not stamp then
		return 0
	end
	local age = nowStamp - stamp
	if age < 0 then
		age = 0
	end
	local delta = nowStamp - stamp
	if delta < 0 then
		delta = -delta
	end
	if delta > 86400 then
		return 0
	end
	return age
end

local function parseUpdate(msg)
	if type(msg) ~= "string" then
		return nil
	end
	local prefix, cmd, zone, name, guid, gs, ilvl, res, rev, stamp = string_match(
		msg,
		"^([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)$"
	)
	if prefix ~= PREFIX or cmd ~= CMD_UPDATE then
		return nil
	end
	zone = trim(zone)
	name = trim(name)
	if not zone or not name or not zoneKey or normZone(zone) ~= zoneKey then
		return nil
	end
	if not validName(name) then
		return nil
	end
	if type(guid) ~= "string" or not string_match(guid, "^0x[0-9A-Fa-f]+$") or #guid > 20 then
		return nil
	end
	gs = parseInt(gs, 1, MAX_GS)
	ilvl = parseInt(ilvl, 0, MAX_ILVL)
	res = parseInt(res, 0, MAX_RES)
	rev = parseInt(rev, 0, 1000000)
	stamp = parseInt(stamp, 1, 9999999999)
	if not gs or not ilvl or not res or not rev or not stamp then
		return nil
	end
	if rev ~= GSX.SCORING_REVISION or not acceptableStamp(stamp) then
		return nil
	end
	if GSX.IsDisplayedScore and not GSX.IsDisplayedScore(gs) then
		return nil
	end
	return {
		zone = zone,
		name = name,
		guid = normGuid(guid),
		gs = gs,
		ilvl = ilvl,
		res = res,
		stamp = stamp,
		age = stampAge(stamp),
	}
end

local function enqueueRaw(payload, front)
	if type(payload) ~= "string" or payload == "" or #payload > MAX_PACKET then
		return
	end
	if front then
		tinsert(rawQueue, 1, payload)
		return
	end
	while #rawQueue >= DUMP_CAP do
		tremove(rawQueue, 1)
	end
	tinsert(rawQueue, payload)
end

function GSX.GetSyncZoneKey()
	return zoneKey
end

local function requestZoneCache()
	if not running or not zoneRaw then
		return
	end
	enqueueRaw(PREFIX .. "#Q#" .. zoneRaw, true)
end

local function sendPresence()
	if not running or not zoneRaw then
		return
	end
	local now = GetTime()
	if lastHAt > 0 and (now - lastHAt) < H_SUPPRESS then
		return
	end
	enqueueRaw(PREFIX .. "#H#" .. zoneRaw .. "#" .. tostring(GSX.SCORING_REVISION or 21), false)
	lastHAt = now
end

local function notePeer()
	lastPeerAt = GetTime()
	pulsePaused = false
	nextDiscoverAt = 0
end

local function resetPeerWatch()
	lastPeerAt = 0
	listenStartedAt = GetTime()
	pulsePaused = false
	nextDiscoverAt = 0
	if dumpMode == "refresh" or dumpMode == "priority" then
		clearDump()
	end
end

local function hasLocalScores()
	if not zoneKey or not GSX.CollectZoneScores then
		return false
	end
	local rows = GSX.CollectZoneScores(zoneKey, true)
	return rows and #rows > 0
end

local function scheduleDiscover()
	if nextDiscoverAt > 0 then
		return
	end
	nextDiscoverAt = GetTime() + REDISCOVER_MIN + math_random() * (REDISCOVER_MAX - REDISCOVER_MIN)
end

local function pulseAllowed()
	if pulsePaused then
		return false
	end
	local now = GetTime()
	local since = lastPeerAt
	if since <= 0 then
		since = listenStartedAt
	end
	if since > 0 and (now - since) >= PEER_SILENCE then
		pulsePaused = true
		if dumpMode == "refresh" or dumpMode == "priority" then
			clearDump()
		end
		scheduleDiscover()
		return false
	end
	return true
end

clearDump = function()
	for i = #dumpRows, 1, -1 do
		dumpRows[i] = nil
	end
	dumpHeader = nil
	dumpMode = nil
end

local function clearRaw()
	for i = #rawQueue, 1, -1 do
		rawQueue[i] = nil
	end
end

local function resetWave(now)
	answersHeard = 0
	sentAnswers = 0
	for hex in pairs(seenWave) do
		seenWave[hex] = nil
	end
	waveUntil = now + WAVE_TTL
end

local function beginWave()
	local now = GetTime()
	if now > waveUntil then
		resetWave(now)
	end
end

local function restartZoneSync()
	clearRaw()
	clearDump()
	replyAt = nil
	lastReplyAt = 0
	targetReplyAt = nil
	targetReplyGuid = nil
	waveUntil = 0
	answersHeard = 0
	sentAnswers = 0
	for hex in pairs(seenWave) do
		seenWave[hex] = nil
	end
	pulseLinesSent = 0
	priorityAt = nil
	for guid in pairs(dirtyLocal) do
		dirtyLocal[guid] = nil
	end
	resetPeerWatch()
	if not readChannelId() then
		channelId = nil
		joinChannel()
	else
		settleChannel()
	end
	if running and zoneKey then
		requestZoneCache()
		sendPresence()
		beginWave()
	end
end

local function syncZone(allowRequest)
	local prev = zoneKey
	refreshZone()
	if not allowRequest or not running or not zoneKey or zoneKey == prev then
		return
	end
	restartZoneSync()
end

local function hexOfGuid(guid)
	guid = normGuid(guid)
	if type(guid) ~= "string" then
		return nil
	end
	local hex = string_match(guid, "^0x([0-9A-Fa-f]+)$")
	if not hex or #hex > 16 then
		return nil
	end
	return hex
end

local function boxHasFocus(box)
	if not box or not box.HasFocus then
		return false
	end
	return box:HasFocus()
end

local function chatBoxOpen()
	if type(ChatEdit_GetActiveWindow) == "function" then
		local box = ChatEdit_GetActiveWindow()
		if not box then
			return false
		end
		if box.HasFocus and not box:HasFocus() then
			return false
		end
		return true
	end
	if boxHasFocus(_G.ChatFrameEditBox) then
		return true
	end
	local windows = NUM_CHAT_WINDOWS or 10
	if windows < 10 then
		windows = 10
	end
	local i
	for i = 1, windows do
		if boxHasFocus(_G["ChatFrame" .. i .. "EditBox"]) then
			return true
		end
	end
	return false
end

local function holdForPlayerChat()
	if chatBoxOpen() then
		return true
	end
	if lastPlayerChatAt > 0 and (GetTime() - lastPlayerChatAt) < CHAT_HOLD then
		return true
	end
	return false
end

local function isOurChannelPayload(msg)
	if type(msg) ~= "string" then
		return false
	end
	local head = string_sub(msg, 1, 5)
	return head == "GSX1#" or head == "GSX1|"
end

local function installChatHook()
	if chatHookInstalled or type(hooksecurefunc) ~= "function" then
		return
	end
	chatHookInstalled = true
	hooksecurefunc("SendChatMessage", function(msg, chatType)
		if not running then
			return
		end
		if chatType == "CHANNEL" and isOurChannelPayload(msg) then
			return
		end
		lastPlayerChatAt = GetTime()
	end)
end

local function sendSlotFree()
	if not channelId then
		return false
	end
	if replyAt or targetReplyAt then
		return false
	end
	if dumpHeader and #dumpRows > 0 then
		return false
	end
	if #rawQueue > 0 then
		return false
	end
	if (GetTime() - lastSendAt) < SEND_GAP then
		return false
	end
	return true
end

local function markSeenBody(body)
	local count = 0
	if type(body) ~= "string" then
		return 0
	end
	for rec in string_gmatch(body, "[^;]+") do
		local age, hex = string_match(rec, "^[^:;|#]+:%d+:%d+:%d+:(%d+):([0-9A-Fa-f]+)$")
		if hex then
			hex = string_upper(hex)
			age = tonumber(age) or 0
			local prev = seenWave[hex]
			if not prev or age < prev then
				seenWave[hex] = age
			end
			count = count + 1
		end
	end
	return count
end

local function noteHeardBatch(sender, body)
	if type(body) ~= "string" or body == "" then
		return
	end
	local key = (sender or "") .. "\0" .. body
	local now = GetTime()
	if key == lastNotedKey and (now - lastNotedAt) < 2 then
		return
	end
	lastNotedKey = key
	lastNotedAt = now
	if now > waveUntil then
		resetWave(now)
	end
	markSeenBody(body)
	answersHeard = answersHeard + 1
end

local function noteSentBatch(body)
	markSeenBody(body)
	answersHeard = answersHeard + 1
	sentAnswers = sentAnswers + 1
end

local function notePulseBody(body)
	if type(body) ~= "string" or body == "" then
		return
	end
	local now = GetTime()
	for rec in string_gmatch(body, "[^;]+") do
		local hex = string_match(rec, "^[^:;|#]+:%d+:%d+:%d+:%d+:([0-9A-Fa-f]+)$")
		if hex then
			lastPulseShared[string_upper(hex)] = now
		end
	end
end

local function rowAge(row, base, ttl)
	if row.age then
		local age = math_floor(row.age)
		if age < 0 then
			age = 0
		elseif age > ttl then
			age = ttl
		end
		return age
	end
	local age = base - math_floor(row.unix or base)
	if age < 0 then
		age = 0
	elseif age > ttl then
		age = ttl
	end
	return age
end

local function sendZoneDump(mode, onlyGuid)
	clearDump()
	if not zoneRaw or not zoneKey or not GSX.CollectZoneScores or not unixNow() then
		return
	end
	mode = mode or "reply"
	local localOnly = mode ~= "reply"
	local rows = GSX.CollectZoneScores(zoneKey, localOnly)
	if not rows or #rows == 0 then
		return
	end
	if mode == "refresh" or mode == "priority" then
		table.sort(rows, function(a, b)
			local ah = hexOfGuid(a.guid)
			local bh = hexOfGuid(b.guid)
			local at = 0
			local bt = 0
			if ah then
				at = lastPulseShared[string_upper(ah)] or 0
			end
			if bh then
				bt = lastPulseShared[string_upper(bh)] or 0
			end
			if at ~= bt then
				return at < bt
			end
			return (a.seen or 0) > (b.seen or 0)
		end)
	else
		table.sort(rows, function(a, b)
			local as = a.seen or 0
			local bs = b.seen or 0
			if as ~= bs then
				return as > bs
			end
			return (a.age or 0) < (b.age or 0)
		end)
	end
	local base = math_floor(unixNow())
	local ttl = GSX.CACHE_TTL or 300
	dumpHeader = string_format("%s#B#%s#%d#%d#", PREFIX, zoneRaw, GSX.SCORING_REVISION, base)
	dumpMode = mode
	for i = 1, #rows do
		local row = rows[i]
		local hex = hexOfGuid(row.guid)
		local guid = hex and ("0x" .. string_upper(hex))
		local include = false
		if hex and validName(row.name) then
			if onlyGuid then
				include = guid == onlyGuid
			elseif mode == "priority" then
				include = dirtyLocal[guid] and true or false
			elseif mode == "refresh" then
				include = true
			else
				local heard = seenWave[string_upper(hex)]
				local age = rowAge(row, base, ttl)
				include = (not heard) or age < heard
			end
		end
		if include then
			hex = string_lower(hex)
			local age = rowAge(row, base, ttl)
			dumpRows[#dumpRows + 1] = {
				hex = string_upper(hex),
				guid = guid,
				age = age,
				rec = string_format("%s:%d:%d:%d:%d:%s", row.name, row.gs, row.ilvl, row.res, age, hex),
			}
		end
	end
	if #dumpRows == 0 then
		clearDump()
	end
end

local function takeDumpMessage()
	local mode = dumpMode
	if mode == "reply" then
		local i = 1
		while dumpHeader and i <= #dumpRows do
			local heard = seenWave[dumpRows[i].hex]
			if heard and (dumpRows[i].age or 0) >= heard then
				tremove(dumpRows, i)
			else
				i = i + 1
			end
		end
	end
	if not dumpHeader or #dumpRows == 0 then
		clearDump()
		return nil
	end
	local slots = ANSWER_CAP - answersHeard
	local maxParts = 100
	if mode == "reply" or mode == "target" then
		if mode == "reply" and slots <= 0 then
			clearDump()
			return nil
		end
	elseif mode == "priority" or mode == "refresh" then
		maxParts = 100
	end
	local parts = {}
	local size = #dumpHeader
	local used = {}
	for n = 1, #dumpRows do
		if #parts >= maxParts then
			break
		end
		local rec = dumpRows[n].rec
		local add = #rec
		if #parts > 0 then
			add = add + 1
		end
		if size + add > MAX_PACKET then
			break
		end
		parts[#parts + 1] = rec
		used[#used + 1] = n
		size = size + add
	end
	if #parts == 0 then
		clearDump()
		return nil
	end
	for n = #used, 1, -1 do
		local row = dumpRows[used[n]]
		if row and row.guid then
			dirtyLocal[row.guid] = nil
		end
		tremove(dumpRows, used[n])
	end
	local header = dumpHeader
	local body = table.concat(parts, ";")
	if #dumpRows == 0 then
		dumpHeader = nil
		dumpMode = nil
	end
	return header .. body, body, mode
end

local function replyDelay()
	local delay = 0.5 + math_random() * 2.5
	local recent = 0
	if zoneKey and GSX.CollectZoneScores then
		local rows = GSX.CollectZoneScores(zoneKey, false)
		if rows then
			for i = 1, #rows do
				if (rows[i].age or 999) <= 60 then
					recent = recent + 1
				end
			end
		end
	end
	if recent >= 6 then
		delay = delay - 0.4
	elseif recent >= 3 then
		delay = delay - 0.2
	end
	if delay < 0.5 then
		delay = 0.5
	end
	return delay
end

local function scheduleZoneReply()
	local t = GetTime()
	if replyAt or (t - lastReplyAt) < REPLY_WAIT then
		return
	end
	if dumpMode == "refresh" or dumpMode == "priority" then
		clearDump()
	end
	beginWave()
	replyAt = t + replyDelay()
end

local function scheduleTargetReply(guid)
	local t = GetTime()
	if targetReplyAt or (t - lastTargetReplyAt) < R_REPLY_WAIT then
		return
	end
	targetReplyGuid = guid
	targetReplyAt = t + 0.4 + math_random() * 1.2
end

local function tryPriority()
	if not pulseAllowed() then
		return
	end
	if not priorityAt or GetTime() < priorityAt then
		return
	end
	if not sendSlotFree() then
		return
	end
	if holdForPlayerChat() then
		return
	end
	sendZoneDump("priority")
	priorityAt = nil
	pulseLinesSent = 0
end

local function tryRefresh()
	if not pulseAllowed() then
		return
	end
	local now = GetTime()
	if (now - lastRefreshAt) < REFRESH_INTERVAL then
		return
	end
	if not sendSlotFree() then
		return
	end
	if holdForPlayerChat() then
		return
	end
	sendZoneDump("refresh")
	pulseLinesSent = 0
	if not dumpHeader then
		lastRefreshAt = now
	end
end

local function tryDiscover()
	if not pulsePaused then
		return
	end
	if GetTime() < nextDiscoverAt then
		return
	end
	if holdForPlayerChat() then
		return
	end
	if hasLocalScores() then
		requestZoneCache()
	end
	sendPresence()
	nextDiscoverAt = GetTime() + REDISCOVER_MIN + math_random() * (REDISCOVER_MAX - REDISCOVER_MIN)
end

local function tryRemoteRequests()
	local now = GetTime()
	if (now - lastRSendAt) < R_GAP then
		return
	end
	if holdForPlayerChat() or not channelId then
		return
	end
	for guid, at in pairs(pendingR) do
		if GSX.GetCached and GSX.GetCached(guid) then
			pendingR[guid] = nil
		elseif now >= at then
			local last = lastRGuidAt[guid] or 0
			if (now - last) >= R_COOLDOWN then
				local hex = hexOfGuid(guid)
				if hex and zoneRaw then
					enqueueRaw(PREFIX .. "#R#" .. zoneRaw .. "#" .. string_lower(hex), false)
					lastRGuidAt[guid] = now
					lastRSendAt = now
				end
			end
			pendingR[guid] = nil
			return
		end
	end
end

function GSX.RequestRemoteScore(guid)
	guid = normGuid(guid)
	if not guid or not running then
		return
	end
	if GSX.GetCached and GSX.GetCached(guid) then
		return
	end
	if pendingR[guid] then
		return
	end
	local last = lastRGuidAt[guid] or 0
	if last > 0 and (GetTime() - last) < R_COOLDOWN then
		return
	end
	pendingR[guid] = GetTime() + R_DELAY
end

function GSX.CancelRemoteScoreRequest(guid)
	guid = normGuid(guid)
	if guid then
		pendingR[guid] = nil
	end
end

function GSX.NoteLocalScore(guid, changed)
	guid = normGuid(guid)
	if not guid then
		return
	end
	if changed then
		dirtyLocal[guid] = true
		if not priorityAt then
			priorityAt = GetTime() + PRIORITY_DELAY
		end
	end
end

local function sendPayload(payload)
	if not payload or type(SendChatMessage) ~= "function" then
		return false
	end
	local id = readChannelId()
	if not id then
		channelId = nil
		return false
	end
	channelId = id
	local lang = nil
	if type(GetDefaultLanguage) == "function" then
		lang = GetDefaultLanguage("player")
	end
	SendChatMessage(payload, "CHANNEL", lang, channelId)
	lastSendAt = GetTime()
	return true
end

local function pumpSend()
	if not running or not channelId then
		return
	end
	local haveDump = dumpHeader ~= nil and #dumpRows > 0
	if #rawQueue == 0 and not haveDump then
		return
	end
	local now = GetTime()
	if holdForPlayerChat() then
		return
	end
	if (now - lastSendAt) < SEND_GAP then
		return
	end
	if #rawQueue > 0 then
		sendPayload(tremove(rawQueue, 1))
		return
	end
	if (dumpMode == "refresh" or dumpMode == "priority") and not pulseAllowed() then
		return
	end
	local payload, body, mode = takeDumpMessage()
	if payload then
		local sentOk = sendPayload(payload)
		if mode == "refresh" or mode == "priority" then
			if sentOk then
				notePulseBody(body)
			end
			pulseLinesSent = pulseLinesSent + 1
			if pulseLinesSent >= PULSE_LINE_CAP or not dumpHeader or #dumpRows == 0 then
				clearDump()
				if mode == "refresh" then
					lastRefreshAt = GetTime()
				end
			end
		elseif mode == "reply" or mode == "target" then
			noteSentBatch(body)
		end
	end
end

function GSX.BroadcastScore()
end

local function handleBatch(msg, sender)
	if not GSX.MergeRemoteScore or not zoneKey then
		return false
	end
	local zone, rev, base, body = string_match(msg, "^" .. PREFIX .. "|B|([^|]*)|([^|]*)|([^|]*)|(.*)$")
	zone = trim(zone)
	if not zone or not body or normZone(zone) ~= zoneKey then
		return false
	end
	rev = parseInt(rev, 0, 1000000)
	base = parseInt(base, 1, 9999999999)
	if not rev or not base or rev ~= GSX.SCORING_REVISION then
		return false
	end
	notePeer()
	noteHeardBatch(sender, body)
	local ttl = GSX.CACHE_TTL or 300
	local changed = false
	for rec in string_gmatch(body, "[^;]+") do
		local name, gs, ilvl, res, age, hex = string_match(rec, "^([^:;|#]+):(%d+):(%d+):(%d+):(%d+):([0-9A-Fa-f]+)$")
		gs = parseInt(gs, 1, MAX_GS)
		ilvl = parseInt(ilvl, 0, MAX_ILVL)
		res = parseInt(res, 0, MAX_RES)
		age = parseInt(age, 0, ttl)
		if validName(name) and gs and ilvl and res and age and hex and #hex <= 16 then
			local stamp = base - age
			if not acceptableStamp(base) then
				stamp = (unixNow() or base) - age
			end
			if GSX.MergeRemoteScore(normGuid("0x" .. hex), name, gs, ilvl, res, stamp, zoneKey, age) then
				changed = true
			end
		end
	end
	return changed
end

local function handleRequest(msg)
	local zone = string_match(msg, "^" .. PREFIX .. "|Q|([^|]*)$")
	zone = trim(zone)
	if not zone or not zoneKey or normZone(zone) ~= zoneKey then
		return false
	end
	notePeer()
	scheduleZoneReply()
	return true
end

local function handlePresence(msg)
	local zone, rev = string_match(msg, "^" .. PREFIX .. "|H|([^|]*)|([^|]*)$")
	zone = trim(zone)
	rev = parseInt(rev, 0, 1000000)
	if not zone or not rev or not zoneKey or normZone(zone) ~= zoneKey then
		return false
	end
	if rev ~= GSX.SCORING_REVISION then
		return false
	end
	notePeer()
	lastHAt = GetTime()
	return true
end

local function handleTarget(msg)
	local zone, hex = string_match(msg, "^" .. PREFIX .. "|R|([^|]*)|([^|]*)$")
	zone = trim(zone)
	if not zone or not hex or not zoneKey or normZone(zone) ~= zoneKey then
		return false
	end
	if not string_match(hex, "^[0-9A-Fa-f]+$") or #hex > 16 then
		return false
	end
	notePeer()
	local guid = normGuid("0x" .. hex)
	if guid and GSX.GetCached and GSX.GetCached(guid) then
		scheduleTargetReply(guid)
	end
	return true
end

function GSX.HandleChannelMessage(msg, sender, channelString, channelName)
	if not isSyncChannel(channelString, channelName) then
		return false
	end
	if isSelf(sender) then
		return false
	end
	msg = extractPayload(msg)
	if not msg then
		return false
	end
	local cmd = string_match(msg, "^" .. PREFIX .. "|([^|]*)")
	if cmd == "B" then
		return handleBatch(msg, sender)
	end
	if cmd == "Q" then
		return handleRequest(msg)
	end
	if cmd == "H" then
		return handlePresence(msg)
	end
	if cmd == "R" then
		return handleTarget(msg)
	end
	local packet = parseUpdate(msg)
	if not packet or not GSX.MergeRemoteScore then
		return false
	end
	notePeer()
	return GSX.MergeRemoteScore(packet.guid, packet.name, packet.gs, packet.ilvl, packet.res, packet.stamp, zoneKey, packet.age) and true or false
end

local function onNotice(...)
	local notice, _, _, channelString, _, _, _, _, channelName = ...
	if notice ~= "YOU_JOINED" and notice ~= "YOU_CHANGED" and notice ~= "YOU_LEFT" then
		return
	end
	if not isSyncChannel(channelString, channelName) then
		return
	end
	if notice == "YOU_LEFT" then
		channelId = nil
		joinChannel()
		return
	end
	settleChannel()
end

local function onEvent(self, event, ...)
	if event == "PLAYER_LOGOUT" then
		GSX.StopChannelSync()
		return
	end
	if event == "CHAT_MSG_CHANNEL" then
		local msg, sender, _, channelString, _, _, _, _, channelName = ...
		GSX.HandleChannelMessage(msg, sender, channelString, channelName)
		return
	end
	if not running then
		return
	end
	if event == "CHAT_MSG_CHANNEL_NOTICE" then
		onNotice(...)
		return
	end
	syncZone(true)
end

local function onUpdate(self, elapsed)
	if not running then
		return
	end
	elapsed = elapsed or 0
	if not channelId then
		joinElapsed = joinElapsed + elapsed
		if joinElapsed >= joinWait then
			joinElapsed = 0
			joinChannel()
		end
	else
		hideElapsed = hideElapsed + elapsed
		if hideElapsed >= 10 then
			hideElapsed = 0
			if not readChannelId() then
				channelId = nil
				joinChannel()
			end
		end
	end
	zoneElapsed = zoneElapsed + elapsed
	if zoneElapsed >= ZONE_POLL then
		zoneElapsed = 0
		syncZone(true)
	end
	if replyAt and GetTime() >= replyAt then
		if holdForPlayerChat() or #rawQueue > 0 or (GetTime() - lastSendAt) < SEND_GAP then
			replyAt = GetTime() + 0.05
		else
			replyAt = nil
			lastReplyAt = GetTime()
			if dumpMode == "refresh" or dumpMode == "priority" then
				clearDump()
			end
			sendZoneDump("reply")
		end
	end
	if targetReplyAt and GetTime() >= targetReplyAt then
		if holdForPlayerChat() or #rawQueue > 0 or (GetTime() - lastSendAt) < SEND_GAP then
			targetReplyAt = GetTime() + 0.05
		else
			local guid = targetReplyGuid
			targetReplyAt = nil
			targetReplyGuid = nil
			lastTargetReplyAt = GetTime()
			if guid then
				sendZoneDump("target", guid)
			end
		end
	end
	tryRemoteRequests()
	tryDiscover()
	tryPriority()
	tryRefresh()
	pumpSend()
end

function GSX.StartChannelSync()
	if running then
		return
	end
	if GSX.IsRuntimeReady and not GSX.IsRuntimeReady() then
		return
	end
	running = true
	installFilter()
	installChatHook()
	refreshZone()
	lastRefreshAt = GetTime()
	resetPeerWatch()
	if zoneKey then
		requestZoneCache()
		sendPresence()
		beginWave()
	end
	frame:SetScript("OnEvent", onEvent)
	frame:SetScript("OnUpdate", onUpdate)
	for i = 1, #CHANNEL_EVENTS do
		frame:RegisterEvent(CHANNEL_EVENTS[i])
	end
	joinChannel()
end

function GSX.StopChannelSync()
	if not running and not channelId then
		return
	end
	running = false
	clearRaw()
	clearDump()
	waveUntil = 0
	answersHeard = 0
	sentAnswers = 0
	for hex in pairs(seenWave) do
		seenWave[hex] = nil
	end
	pulseLinesSent = 0
	for hex in pairs(lastPulseShared) do
		lastPulseShared[hex] = nil
	end
	for guid in pairs(dirtyLocal) do
		dirtyLocal[guid] = nil
	end
	for guid in pairs(pendingR) do
		pendingR[guid] = nil
	end
	lastPlayerChatAt = 0
	lastPeerAt = 0
	listenStartedAt = 0
	pulsePaused = false
	nextDiscoverAt = 0
	replyAt = nil
	targetReplyAt = nil
	priorityAt = nil
	if channelId and LeaveChannelByName then
		pcall(LeaveChannelByName, CHANNEL_NAME)
	end
	channelId = nil
end

frame:SetScript("OnEvent", onEvent)
frame:RegisterEvent("CHAT_MSG_CHANNEL")
installFilter()
